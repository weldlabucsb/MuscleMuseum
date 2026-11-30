% filepath: c:\Users\Nicole\Documents\MuscleMuseum\src\trial\becExp\BecAnalysis\KapitzaPhaseDiagram.m
classdef KapitzaPhaseDiagram < BecAnalysis
    %:class:`KapitzaPhaseDiagram` live 1D/2D parameter scan analysis for Kapitza pendulum.
    
    properties
        MetricName string = "StdDev2" % Legacy: "IPR","IPR2","CentralAtomFraction","StdDev","StdDev2","ExcessKurtosis","FringeVisibility","FourierPower"; profile metrics (see ProfileMetrics): "Width","QuantileWidth","IPRWidth","CoreWidth","TailFraction","EscapeDistance","Asymmetry","AtomNumber"
        InvertOmegaAxis logical = true % Low frequencies at top of image
        NoiseFloor double = 0 % Legacy StdDev2/ExcessKurtosis only: per-pixel cutoff as fraction of peak

        % --- Preprocessing for the profile metrics. Defaults leave the data untouched
        % (no crop, no background, no window) so the raw result can be inspected first.
        BackgroundMethod string {mustBeMember(BackgroundMethod,["None","EdgeMean","SideBand"])} = "None" % "SideBand": per-row background from the atom-free columns beside the cloud (recommended); "EdgeMean": mean of both y-ends of the profile (as in StdDev2)
        BgEdgeFraction double = 0.10 % EdgeMean only: fraction of the profile at each y-end treated as background
        TransverseCrop string {mustBeMember(TransverseCrop,["None","Auto"])} = "None" % "Auto": sum only the columns holding the cloud (found per run from the x-profile)
        TransverseCropSigma double = 3 % Auto crop / SideBand cloud half-width, in units of the transverse sigma (FWHM/2.355)
        NoiseSigma double = 0 % >0: analyse only the outermost y-span where the smoothed profile exceeds NoiseSigma x per-pixel noise; 0 = off. Keep <~1: larger values also cut faint, broad (escaping) components, i.e. the signal

        SmoothPx double = 5 % Smoothing window [px] used ONLY for locating things (crop, peak, window); metrics use unsmoothed data
        QuantileLevel double = 0.1 % QuantileWidth: interval holding the central (1-2q) of the atoms
        TailCenter string {mustBeMember(TailCenter,["Trial","Run","Peak"])} = "Trial" % Center for TailFraction and EscapeDistance: "Trial" = median atom position over all runs (trap center), "Run" = this run's median atom position, "Peak" = brightest peak (original behaviour). Asymmetry always uses "Trial"
        EscapeQuantile double = 0.9 % EscapeDistance: fraction of atoms within the reported distance of the center (0.5 = typical, 0.9 = outer extent)
        TailSigmas double = 3 % TailFraction half-window in units of a reference sigma: 10th-percentile QuantileWidth of the scan ("Trial"/"Run") or this run's peak sigma ("Peak")
        TailWindowUm double = NaN % TailFraction: fixed half-window [um] (e.g. size of an unmodulated cloud), overrides TailSigmas; NaN = auto
        UseDimensionlessAxes logical = true % Toggle between alpha/Omega or raw variables
        ModDepthVariable string = "hw_KPModDepthAlpha" % HardwareData field storing dimensionless alpha (fixed value display in 1D freq scans)
        ModFreqVariable string = "hw_KPModFreq" % HardwareData field storing modulation frequency in Hz (fixed value display in 1D depth scans)
    end

    properties (SetAccess = protected)
        MetricValue double % 1D array of computed metric per run
    end

    properties (Constant, Hidden)
        % Metrics computed from the shared preprocessing pipeline (preprocessProfile)
        ProfileMetrics = ["Width","QuantileWidth","IPRWidth","CoreWidth","TailFraction","EscapeDistance","Asymmetry","AtomNumber"]
        % Profile metrics measured about a scan-wide center (recomputed for all runs at each figure update)
        CenterMetrics = ["TailFraction","EscapeDistance","Asymmetry"]
    end

    properties (Hidden, Transient)
        PhaseImage % Handle to imagesc object
        DimensionlessScaleCache = struct('beta', [], 'f0', [], 'ok', false) % Cache to avoid rebuilding OpticalLattice every call
        ProfileData % Per-run y-profiles (atoms/row, after background + window), for trial-level TailFraction references
        ProfileDyUm % Pixel size [um] of ProfileData
        RunCenterUm % Per-run median atom position [um]
        RunSigmaUm % Per-run QuantileWidth [um]
        RunPeakUm % Per-run brightest-peak position [um]
        RunCoreSigmaUm % Per-run CoreWidth [um]
    end

    methods
        function obj = KapitzaPhaseDiagram(becExp)
            obj@BecAnalysis(becExp)
            obj.Chart(1) = Chart(...
                name = "Kapitza Phase Diagram",...
                num = 45, ...
                fpath = fullfile(becExp.DataAnalysisPath, "KapitzaPhaseDiagram"),...
                loc = [0.6936, 0.05],...
                size = [0.3069, 0.45]...
            );
        end

        function initialize(obj)
            fig = obj.Chart(1).initialize;
            if ~ishandle(fig)
                return
            end
            
            becExp = obj.BecExp;
            
            % Ensure Ad analysis is present -- KapitzaPhaseDiagram depends on
            % becExp.Ad.AdData (live atomic density), mirroring how AtomNumber
            % and KapitzaDirac declare their dependencies.
            if ~isprop(becExp, "Ad")
                becExp.addAnalysis("Ad")
            end
            
            obj.MetricValue = [];
            obj.ProfileData = [];
            obj.RunCenterUm = [];
            obj.RunSigmaUm = [];
            obj.RunPeakUm = [];
            obj.RunCoreSigmaUm = [];
            obj.DimensionlessScaleCache = struct('beta', [], 'f0', [], 'ok', false); % Reset cache for new trial

            ax = gca(fig);
            obj.PhaseImage = imagesc(ax, []);
            ax.Colormap = parula;
            cb = colorbar(ax);
            cb.Label.Interpreter = "latex";
            
            if obj.InvertOmegaAxis
                ax.YDir = "reverse";
            else
                ax.YDir = "normal";
            end
            
            ax.FontSize = 12;
        end

        function updateData(obj, runIdx)
            becExp = obj.BecExp;
            
            % Use live atomic column density (matches AtomNumber.updateData).
            % becExp.Ad.AdData is populated per-run during live acquisition
            % (Ad.update) and reconstructed for offline-reloaded trials via
            % Ad.refresh -- do NOT use Od.RoiData (raw optical depth) or a
            % nonexistent Ad.RoiData property.
            if size(becExp.Ad.AdData, 3) < runIdx
                return % Not yet computed for this run
            end
            adData = becExp.Ad.AdData(:,:,runIdx);
            
            pixelSize = becExp.Acquisition.PixelSizeReal;
            
            % Compute Metric
            if ismember(obj.MetricName, obj.ProfileMetrics)
                [prof, y, info] = obj.preprocessProfile(adData, pixelSize);
                % Keep per-run profile + summary so TailFraction can use scan-wide references
                obj.ProfileData(:, runIdx) = prof .* info.win;
                obj.ProfileDyUm = pixelSize * 1e6;
                obj.RunCenterUm(end+1:runIdx) = NaN; % pad skipped runs with NaN, not 0
                obj.RunSigmaUm(end+1:runIdx) = NaN;
                obj.RunPeakUm(end+1:runIdx) = NaN;
                obj.RunCoreSigmaUm(end+1:runIdx) = NaN;
                obj.RunCenterUm(runIdx) = info.yMedian;
                obj.RunSigmaUm(runIdx) = info.sigmaQ;
                obj.RunPeakUm(runIdx) = info.yPeak;
                obj.RunCoreSigmaUm(runIdx) = info.coreSigma;
                obj.MetricValue(runIdx) = obj.profileMetricValue(prof, y, info, pixelSize, obj.MetricName);
                return
            end
            switch obj.MetricName
                case "IPR"
                    val = obj.computeIPR(adData);
                case {"IPR2", "IPR22"} % "IPR22" kept for backwards compatibility (was a typo)
                    val = obj.computeIPR2(adData);
                case "CentralAtomFraction"
                    val = obj.computeCentralAtomFraction(adData);
                case "StdDev"
                    val = obj.computeStDev(adData, pixelSize);
                case "StdDev2"
                    val = obj.computeStDevWithBgSub(adData, pixelSize, obj.NoiseFloor);
                case "ExcessKurtosis"
                    val = obj.computeKurtosis(adData, pixelSize, obj.NoiseFloor);
                case "FringeVisibility"
                    val = obj.computeVisibility(adData);
                case "FourierPower"
                    val = obj.computeFFTPower(adData);
                otherwise
                    val = obj.computeStDevWithBgSub(adData, pixelSize, obj.NoiseFloor);
            end
            
            obj.MetricValue(runIdx) = val;
        end

        function updateFigure(obj, ~)
            if ~ishandle(obj.Chart(1).Figure) || isempty(obj.MetricValue)
                return
            end
            if ismember(obj.MetricName, obj.CenterMetrics)
                obj.recomputeCenterMetrics(); % scan-wide reference changes as runs arrive
            end
            fig = obj.Chart(1).Figure;
            ax = gca(fig);
            
            if obj.isScan2D()
                obj.updateFigure2D(ax);
            else
                obj.updateFigure1D(ax);
            end
        end

        function updateFigure2D(obj, ax)
            % Use BecAnalysis 2D utilities
            [xRaw, yRaw] = obj.get2DPlotData();
            if isempty(xRaw) || isempty(yRaw)
                return; % Not a 2D scan yet
            end
            
            xPlot = xRaw;
            yPlot = yRaw;
            
            % Convert to dimensionless if selected
            if obj.UseDimensionlessAxes
                [beta, f0, ok] = obj.computeDimensionlessScales();
            else
                ok = false;
            end
            
            if obj.UseDimensionlessAxes && ok
                xPlot = xRaw * beta;
                yPlot = yRaw / f0;
                
                ax.XLabel.String = "$\alpha$";
                ax.XLabel.Interpreter = "latex";
                ax.YLabel.String = "$\Omega$";
                ax.YLabel.Interpreter = "latex";
                ax.XLabel.FontSize = 14;
                ax.YLabel.FontSize = 14;
            else
                % Either UseDimensionlessAxes is off, OR the conversion failed --
                % in both cases, plot raw values and label axes to match, rather
                % than silently reusing stale alpha/Omega labels from an earlier
                % successful call (which produced mismatched labels vs. values).
                if obj.UseDimensionlessAxes && ~ok
                    obj.BecExp.displayLog(...
                        "KapitzaPhaseDiagram: dimensionless conversion failed -- falling back to raw scan variable units for this figure.", ...
                        "warning");
                end
                try
                    xName = obj.BecExp.ScannedVariable;
                    xUnit = obj.BecExp.ScannedVariableUnit;
                    yName = obj.BecExp.ScannedVariable2;
                    yUnit = obj.BecExp.ScannedVariableUnit2;
                    
                    if xUnit ~= "" && xUnit ~= "None", xName = xName + " (" + xUnit + ")"; end
                    if yUnit ~= "" && yUnit ~= "None", yName = yName + " (" + yUnit + ")"; end
                    
                    ax.XLabel.String = localLatexEscape(xName);
                    ax.YLabel.String = localLatexEscape(yName);
                catch
                    ax.XLabel.String = "Scan Variable 1";
                    ax.YLabel.String = "Scan Variable 2";
                end
                ax.XLabel.Interpreter = "latex";
                ax.YLabel.Interpreter = "latex";
                ax.XLabel.FontSize = 14;
                ax.YLabel.FontSize = 14;
            end
            
            metric2D = obj.reshapeDataTo2D(obj.MetricValue);

            % Update heatmap
            obj.PhaseImage.XData = xPlot;
            obj.PhaseImage.YData = yPlot;
            obj.PhaseImage.CData = metric2D;
            obj.PhaseImage.AlphaData = double(~isnan(metric2D)); % NaN (failed/no-signal) tiles transparent instead of min color

            % Smart Axis Ticks and Padding
            uX = unique(xPlot);
            uY = unique(yPlot);
            
            % Calculate half-pixel spacing to perfectly border the tiles
            if length(uX) > 1, dx = uX(2)-uX(1); else, dx = 1; end
            if length(uY) > 1, dy = abs(uY(2)-uY(1)); else, dy = 1; end
            
            ax.XLim = [min(xPlot) - dx/2, max(xPlot) + dx/2];
            ax.YLim = [min(yPlot) - dy/2, max(yPlot) + dy/2];
            
            if length(uX) <= 6
                ax.XTick = uX;
                ax.XTickLabel = string(num2str(uX(:), '%.4g')); % Clean format (e.g. 27.11)
            else
                ax.XTickMode = 'auto'; % Let MATLAB pick nice spacing
                ax.XTickLabelMode = 'auto';
            end
            
            if length(uY) <= 6
                ax.YTick = uY;
                ax.YTickLabel = string(num2str(uY(:), '%.4g'));
            else
                ax.YTickMode = 'auto';
                ax.YTickLabelMode = 'auto';
            end
            
            obj.applyColorLimitsAndColorbar(ax, metric2D);
            obj.buildTitle(ax);
        end

        function updateFigure1D(obj, ax)
                   becExp = obj.BecExp;
            freqScanned = obj.isFreqScanned();
            
            % Pull raw scanned variable across runs
            try
                scanRaw = becExp.HardwareData.(char(becExp.ScannedVariable));
            catch
                return
            end
            scanRaw = scanRaw(:)';
            nRuns = min(length(scanRaw), length(obj.MetricValue));
            scanRaw = scanRaw(1:nRuns);
            metric1D = obj.MetricValue(1:nRuns);
            
            % Group and average repeated shots at the same scanned value
            % (mirrors computeAveErr in the external analysis scripts -- without
            % this, repeated shots at identical alpha/Omega values get plotted as
            % separate noisy columns instead of one averaged, smooth value).
            [uniqueScan, ~, groupIdx] = unique(scanRaw);
            avgMetric = accumarray(groupIdx(:), metric1D(:), [], @mean)';
            
            scanRaw = uniqueScan;
            metric1D = avgMetric;
            
            [beta, f0, dimensionlessOk] = obj.computeDimensionlessScales();
            
            % Fixed (non-scanned) value, pulled directly from HardwareData (constant across the scan)
            try
                if freqScanned
                    fixedVal = becExp.HardwareData.(char(obj.ModDepthVariable))(1); % raw alpha
                    if obj.UseDimensionlessAxes && dimensionlessOk
                        fixedVal = fixedVal * beta; % scale to dimensionless alpha
                    end
                else
                    fixedVal = becExp.HardwareData.(char(obj.ModFreqVariable))(1); % raw Hz
                end
            catch
                fixedVal = NaN;
            end
            
            if freqScanned
                % Scanned variable = frequency -> vertical single-column heatmap (y = Omega)
                yRaw = scanRaw; % already unique + sorted from grouping step above
                metricSorted = metric1D;
                
                if obj.UseDimensionlessAxes && dimensionlessOk
                    yPlot = yRaw / f0;
                    fixedLabelStr = "$\alpha = " + num2str(fixedVal, '%.4g') + "$";
                    yLabelStr = "$\Omega$";
                else
                    yPlot = yRaw;
                    yUnit = becExp.ScannedVariableUnit;
                    yName = becExp.ScannedVariable;
                    if yUnit ~= "" && yUnit ~= "None", yName = yName + " (" + yUnit + ")"; end
                    yLabelStr = localLatexEscape(yName);
                    fixedLabelStr = localLatexEscape(obj.ModDepthVariable) + " = " + num2str(fixedVal, '%.4g');
                end
                
                obj.PhaseImage.XData = [1 2];
                obj.PhaseImage.YData = yPlot;
                obj.PhaseImage.CData = metricSorted(:); % Nx1 column strip
                
                ax.YLabel.String = yLabelStr;
                ax.XLabel.String = fixedLabelStr;
                ax.XTick = [];
                
                if length(yPlot) > 1, dy = abs(yPlot(2)-yPlot(1)); else, dy = 1; end
                ax.YLim = [min(yPlot)-dy/2, max(yPlot)+dy/2];
                ax.XLim = [0.5 2.5];
            else
                % Scanned variable = depth -> horizontal single-row heatmap (x = alpha)
                xRaw = scanRaw; % already unique + sorted from grouping step above
                metricSorted = metric1D;
                
                if obj.UseDimensionlessAxes && dimensionlessOk
                    xPlot = xRaw * beta;
                    fixedLabelStr = "$\Omega = " + num2str(fixedVal / f0, '%.4g') + "$";
                    xLabelStr = "$\alpha$";
                else
                    xPlot = xRaw;
                    xUnit = becExp.ScannedVariableUnit;
                    xName = becExp.ScannedVariable;
                    if xUnit ~= "" && xUnit ~= "None", xName = xName + " (" + xUnit + ")"; end
                    xLabelStr = localLatexEscape(xName);
                    fixedLabelStr = localLatexEscape(obj.ModFreqVariable) + " = " + num2str(fixedVal, '%.4g');
                end
                
                obj.PhaseImage.XData = xPlot;
                obj.PhaseImage.YData = [1 2];
                obj.PhaseImage.CData = metricSorted; % 1xN row strip
                
                ax.XLabel.String = xLabelStr;
                ax.YLabel.String = fixedLabelStr;
                ax.YTick = [];
                
                if length(xPlot) > 1, dx = xPlot(2)-xPlot(1); else, dx = 1; end
                ax.XLim = [min(xPlot)-dx/2, max(xPlot)+dx/2];
                ax.YLim = [0.5 2.5];
            end
            
            ax.XLabel.Interpreter = "latex";
            ax.YLabel.Interpreter = "latex";
            ax.XLabel.FontSize = 14;
            ax.YLabel.FontSize = 14;
            obj.PhaseImage.AlphaData = double(~isnan(obj.PhaseImage.CData));

            obj.applyColorLimitsAndColorbar(ax, metricSorted);
            obj.buildTitle(ax);
        end

        function drawTheoryCurves(obj)
            % Function called by user via AppDesigner button to overlay theory boundaries
            if ~ishandle(obj.Chart(1).Figure)
                return;
            end
            
            fig = obj.Chart(1).Figure;
            ax = gca(fig);
            hold(ax, 'on');
            
            % Clean up any old theory lines first
            oldLines = findobj(ax, 'Tag', 'TheoryLine');
            delete(oldLines);
            
            if obj.isScan2D()
                obj.drawTheoryCurves2D(ax);
            else
                obj.drawTheoryCurves1D(ax);
            end
            
            hold(ax, 'off');
        end

        function drawTheoryCurves2D(obj, ax)
            [xRaw, ~] = obj.get2DPlotData();
            if isempty(xRaw)
                return;
            end
            
            % Axis definitions
            try
                beta = obj.BecExp.HardwareData.hw_KPModDepthBeta(1);
                isInverted = obj.BecExp.HardwareData.hw_KPIsInverted(1);
            catch
                beta = 1; % Fallback
                isInverted = true;
            end
            
            xPlotScale = 1;
            if obj.UseDimensionlessAxes
                xPlotScale = beta;
            end
            
            alphaTheory = linspace(min(xRaw)*beta, max(xRaw)*beta, 1000);
            boundalphaTheory = linspace(max(min(xRaw)*beta, 250/139 + 1e-9), max(xRaw)*beta, 1000);
            
            b1 = obj.kpClassicalBoundary(alphaTheory, 1);
            b2 = obj.kpClassicalBoundary(boundalphaTheory, 2);
            b3 = obj.kpClassicalBoundary(alphaTheory, 3);
            
            % We will plot against configured X-scale, and use raw Omega (since Y is Omega theory bound)
            if isInverted
                plot(ax, alphaTheory / beta * xPlotScale, b1, '--w', 'LineWidth', 1.5, 'Tag', 'TheoryLine');
                plot(ax, boundalphaTheory / beta * xPlotScale, b2, '--w', 'LineWidth', 1.5, 'Tag', 'TheoryLine');
            else
                plot(ax, alphaTheory / beta * xPlotScale, b3, '--w', 'LineWidth', 1.5, 'Tag', 'TheoryLine');
            end
        end

        function drawTheoryCurves1D(obj, ax)
            becExp = obj.BecExp;
            
            try
                isInverted = becExp.HardwareData.hw_KPIsInverted(1);
            catch
                isInverted = true;
            end
            
            freqScanned = obj.isFreqScanned();
            [beta, f0, dimensionlessOk] = obj.computeDimensionlessScales();
            
            if freqScanned
                % X is the fixed alpha "column"; boundary crossings are horizontal lines in Omega
                try
                    alphaFixed = becExp.HardwareData.(char(obj.ModDepthVariable))(1); % raw alpha
                    if obj.UseDimensionlessAxes && dimensionlessOk
                        alphaFixed = alphaFixed * beta;
                    end
                catch
                    return
                end
                
                if isInverted
                    omega1 = obj.kpClassicalBoundary(alphaFixed, 1);
                    omega2 = obj.kpClassicalBoundary(alphaFixed, 2);
                    yline(ax, omega1, '--w', 'LineWidth', 1.75, 'Tag', 'TheoryLine');
                    yline(ax, omega2, '--w', 'LineWidth', 1.75, 'Tag', 'TheoryLine');
                else
                    omega3 = obj.kpClassicalBoundary(alphaFixed, 3);
                    yline(ax, omega3, '--w', 'LineWidth', 1.75, 'Tag', 'TheoryLine');
                end
            else
                % Y is the fixed Omega "row"; boundary crossings are vertical lines in alpha
                try
                    omegaFixedRaw = becExp.HardwareData.(char(obj.ModFreqVariable))(1); % raw Hz
                catch
                    return
                end
                if ~dimensionlessOk
                    return % Cannot solve boundary without f0
                end
                omegaFixed = omegaFixedRaw / f0;
                
                if isInverted
                    alpha1 = obj.kpClassicalBoundaryInverse(omegaFixed, 1);
                    alpha2 = obj.kpClassicalBoundaryInverse(omegaFixed, 2);
                    xline(ax, alpha1, '--w', 'LineWidth', 1.75, 'Tag', 'TheoryLine');
                    xline(ax, alpha2, '--w', 'LineWidth', 1.75, 'Tag', 'TheoryLine');
                else
                    alpha3 = obj.kpClassicalBoundaryInverse(omegaFixed, 3);
                    xline(ax, alpha3, '--w', 'LineWidth', 1.75, 'Tag', 'TheoryLine');
                end
            end
        end

        %% Scan-type helpers
        function tf = isScan2D(obj)
            tf = true; % Preserve old (2D) behavior if check fails
            try
                tf = obj.BecExp.ScannedVariable2 ~= "None";
            catch
            end
        end

        function tf = isFreqScanned(obj)
            tf = false;
            try
                tf = obj.BecExp.ScannedVariableUnit == "Hz";
            catch
            end
        end

        function [beta, f0, ok] = computeDimensionlessScales(obj)
            % Cache result -- constructing OpticalLattice/Laser/Atom is expensive,
            % and beta/f0 are constant for the whole trial (depend only on fixed
            % HardwareData values), so recomputing per-run is wasteful.
            if obj.DimensionlessScaleCache.ok
                beta = obj.DimensionlessScaleCache.beta;
                f0 = obj.DimensionlessScaleCache.f0;
                ok = true;
                return
            end
            
            beta = 1; f0 = 1; ok = false;
            try
                becExp = obj.BecExp;
                beta = becExp.HardwareData.hw_KPModDepthBeta(1);
                V0 = becExp.HardwareData.hw_KPDepthEr(1);
                
                atom = getAtom("Lithium7");
                laser = Laser(wavelength = 1064e-9, power = 1);
                ol = OpticalLattice(atom, laser);
                ol.DepthSpec = V0 * ol.RecoilEnergy;
                f0 = ol.HarmonicFrequency;
                ok = true;
                
                obj.DimensionlessScaleCache = struct('beta', beta, 'f0', f0, 'ok', true);
            catch
                obj.BecExp.displayLog("Failed to compute Dimensionless axes. Check HardwareData variables.", "warning");
            end
        end

        function applyColorLimitsAndColorbar(obj, ax, metricData)
            % Center color limits around exactly 0 for Excess Kurtosis
            if obj.MetricName == "ExcessKurtosis"
                maxAbs = 0.75*max(abs(metricData(:)));
                if isempty(maxAbs) || maxAbs == 0, maxAbs = 0.75; end % Fallback for empty/zero grids
                clim(ax, [-maxAbs, maxAbs]);
            elseif obj.MetricName == "Asymmetry" % symmetric about 0 so the sign is readable
                maxAbs = max(abs(metricData(:)));
                if isempty(maxAbs) || ~isfinite(maxAbs) || maxAbs == 0, maxAbs = 1; end
                clim(ax, [-maxAbs, maxAbs]);
            else
                clim(ax, 'auto'); % Auto scale for all other metrics
            end
            
            % Update Colorbar Label
            cb = colorbar(ax);
            cb.Label.String = obj.metricLabel();
            cb.Label.Interpreter = "latex";
            cb.Label.FontSize = 14;
        end

        function s = metricLabel(obj)
            % Colorbar label: metric name, units, and the preprocessing that produced it
            % (so a saved figure records its own settings).
            s = obj.MetricName;
            if ismember(obj.MetricName, obj.ProfileMetrics)
                if ismember(obj.MetricName, ["Width","QuantileWidth","IPRWidth","CoreWidth","EscapeDistance"])
                    s = s + " ($\mu$m)";
                end
                opts = strings(0);
                if obj.BackgroundMethod ~= "None", opts(end+1) = obj.BackgroundMethod; end
                if obj.TransverseCrop ~= "None", opts(end+1) = "crop " + obj.TransverseCropSigma + "$\sigma$"; end
                if obj.NoiseSigma > 0, opts(end+1) = "win " + obj.NoiseSigma + "$\sigma$"; end
                if ~isempty(opts), s = s + " [" + strjoin(opts, ", ") + "]"; end
            elseif (obj.MetricName == "StdDev2" || obj.MetricName == "ExcessKurtosis") && obj.NoiseFloor > 0
                s = s + " (" + num2str(obj.NoiseFloor * 100) + "\% Cutoff)";
            end
        end

        function buildTitle(obj, ax)
            % Build Title String (shared between 1D and 2D)
            V0 = NaN;
            try V0 = obj.BecExp.HardwareData.hw_KPDepthEr(1); catch, end
            
            isInverted = obj.InvertOmegaAxis;
            try isInverted = obj.BecExp.HardwareData.hw_KPIsInverted(1); catch, end
            
            invStr = "Non-Inverted";
            if isInverted, invStr = "Inverted"; end
            
            % Determine whether to display t_mod or N_cycles
            timeOrCyclesStr = "t_{\mathrm{mod}} = \mathrm{NaN~ms}";
            try
                timeArray = obj.BecExp.HardwareData.hw_KPModTimeScan;
                modTimeRaw = timeArray(1);
                
                isTimeVarying = length(unique(timeArray)) > 1;
                
                if isTimeVarying
                    nCycles = obj.BecExp.HardwareData.hw_KPModNCycle(1);
                    timeOrCyclesStr = "N_{\mathrm{cycles}} = " + num2str(nCycles);
                else
                    tMod = modTimeRaw * 1000; % Convert to ms
                    timeOrCyclesStr = "t_{\mathrm{mod}} = " + num2str(tMod) + "~\mathrm{ms}";
                end
            catch
                % Fallback if hardware arrays are missing
            end
            
            ax.Title.String = "$(\#" + obj.BecExp.SerialNumber + ")\ V_0 = " + num2str(V0) + ...
                "~E_{\mathrm{R}},\ \mathrm{" + invStr + "},~" + timeOrCyclesStr + "$";
            ax.Title.Interpreter = "latex";
            ax.Title.FontSize = 16;
        end

        %% Profile-metric pipeline
        function [prof, y, info] = preprocessProfile(obj, adData, px)
            % Collapse one AD image (rows = y = lattice, cols = x) to a y-profile in atoms per
            % pixel row. Every position/size is taken from the data itself:
            %   1) cloud x-position/extent  2) background  3) noise  4) core peak  5) signal window
            adData(~isfinite(adData)) = 0;
            [nY, nX] = size(adData);
            sp = max(1, obj.SmoothPx);

            % 1) Transverse extent: FWHM of the x-profile around its maximum. The dynamics is
            %    along y only, so the cloud's x-extent is set by the transverse confinement.
            %    (Median baseline assumes the cloud fills less than half the ROI width.)
            xProf = sum(adData, 1);
            xs = smoothdata(xProf - median(xProf), "gaussian", sp);
            [xPk, xc] = max(xs);
            cloudCols = 1:nX;
            if xPk > 0
                [lo, hi] = localHalfMax(xs, xc);
                hw = ceil(obj.TransverseCropSigma * max(1, (hi - lo) / 2.355));
                cloudCols = max(1, xc - hw) : min(nX, xc + hw);
            end
            sideCols = setdiff(1:nX, cloudCols);
            sumCols = 1:nX;
            if obj.TransverseCrop == "Auto"
                sumCols = cloudCols; % Empty columns only add noise (and offset) to every y-row
            end
            profRaw = sum(adData(:, sumCols), 2) * px^2;

            % 2) Background
            switch obj.BackgroundMethod
                case "SideBand"
                    % Columns beside the cloud see the same y-dependent dust/fringe residuals but
                    % never atoms -- unlike the y-ends, which fast-moving atoms can reach. Per row,
                    % fit bg = a + b*x (slope only if both sides exist), then smooth a,b along y.
                    if numel(sideCols) >= 2
                        twoSided = any(sideCols < cloudCols(1)) && any(sideCols > cloudCols(end));
                        A = ones(numel(sideCols), 1);
                        if twoSided, A = [A, sideCols(:)]; end
                        coef = smoothdata(A \ adData(:, sideCols).', 2, "movmean", sp); % (1 or 2) x nY
                        bg = repmat(coef(1, :).', 1, nX);
                        if twoSided, bg = bg + coef(2, :).' * (1:nX); end
                        adData = adData - bg;
                    end
                    prof = sum(adData(:, sumCols), 2) * px^2;
                case "EdgeMean"
                    nE = max(1, round(nY * obj.BgEdgeFraction));
                    prof = profRaw - mean(profRaw([1:nE, nY-nE+1:nY]));
                otherwise
                    prof = profRaw;
            end

            % 3) Per-pixel noise: robust (MAD) std of pixel-to-pixel differences. The smooth atomic
            %    signal barely contributes, so no region has to be assumed empty.
            d = diff(prof);
            sigma = 1.4826 * median(abs(d - median(d))) / sqrt(2);

            % 4) Core = densest feature, located on a smoothed copy
            dy = px * 1e6; % um per pixel
            y = (1:nY)' * dy;
            ps = smoothdata(prof, "gaussian", sp);
            [pk, iPk] = max(ps);
            coreSigma = NaN;
            if pk > 0
                [lo, hi] = localHalfMax(ps, iPk);
                coreSigma = (hi - lo) * dy / 2.355;
            end

            % 5) Optional window: keep the outermost y-span where the smoothed profile exceeds
            %    NoiseSigma*sigma (runs shorter than the smoothing kernel = specks, ignored).
            %    Noise inside the span is kept (zero-mean -> unbiased moments), gaps between
            %    separated lobes are not cut, and far-tail noise loses its (y-yc)^2 leverage.
            win = true(nY, 1);
            if obj.NoiseSigma > 0
                above = ps > obj.NoiseSigma * sigma;
                e = diff([false; above; false]);
                st = find(e == 1);
                en = find(e == -1) - 1;
                ok = (en - st + 1) >= sp;
                win(:) = false; % Nothing detected -> metric NaN rather than a noise number
                if any(ok)
                    win(min(st(ok)) : max(en(ok))) = true;
                end
            end
            % 6) Atom-weighted position summary: median position and QuantileWidth
            yq = localQuantiles(y, prof .* win, [obj.QuantileLevel, 0.5, 1 - obj.QuantileLevel]);
            sigmaQ = (yq(3) - yq(1)) / (2 * sqrt(2) * erfinv(1 - 2 * obj.QuantileLevel));
            info = struct('sigma', sigma, 'win', win, 'ps', ps, 'profRaw', profRaw, ...
                'cloudCols', cloudCols, 'yPeak', y(iPk), 'coreSigma', coreSigma, ...
                'yMedian', yq(2), 'sigmaQ', sigmaQ);
        end

        function yc = refCenter(obj, info, mode)
            % Reference center [um]. "Trial": median atom position over the scan = trap center
            % (falls back to this run's median before any scan data exist); "Run": this run's
            % median atom position; "Peak": brightest peak (poor for multimodal profiles).
            switch mode
                case "Peak"
                    yc = info.yPeak;
                case "Run"
                    yc = info.yMedian;
                otherwise
                    yc = info.yMedian;
                    c = obj.RunCenterUm(isfinite(obj.RunCenterUm));
                    if ~isempty(c)
                        yc = median(c);
                    end
            end
        end

        function [yc, hw] = tailWindow(obj, info)
            % TailFraction window: centered on refCenter(TailCenter) and sized from the most
            % compact clouds in the scan (10th-percentile QuantileWidth), so TailFraction is the
            % "fraction of atoms outside the region a compact cloud occupies".
            yc = obj.refCenter(info, obj.TailCenter);
            if obj.TailCenter == "Peak"
                s = info.coreSigma;
            else
                s = info.sigmaQ; % fallback before any scan reference exists
                ref = sort(obj.RunSigmaUm(isfinite(obj.RunSigmaUm)));
                if ~isempty(ref)
                    s = ref(max(1, ceil(0.1 * numel(ref))));
                end
            end
            hw = obj.TailSigmas * s;
            if isfinite(obj.TailWindowUm) && obj.TailWindowUm > 0
                hw = obj.TailWindowUm;
            end
        end

        function recomputeCenterMetrics(obj)
            % Re-evaluate the center-referenced metrics (CenterMetrics) for all stored runs, so
            % every tile uses the same scan-wide reference (it changes as runs arrive).
            nR = min([numel(obj.MetricValue), size(obj.ProfileData, 2), numel(obj.RunCenterUm), numel(obj.RunPeakUm)]);
            y = (1:size(obj.ProfileData, 1))' * obj.ProfileDyUm;
            for r = 1:nR
                info = struct('win', true(size(y)), 'yMedian', obj.RunCenterUm(r), ...
                    'sigmaQ', obj.RunSigmaUm(r), 'yPeak', obj.RunPeakUm(r), 'coreSigma', obj.RunCoreSigmaUm(r));
                obj.MetricValue(r) = obj.profileMetricValue(obj.ProfileData(:, r), y, info, ...
                    obj.ProfileDyUm * 1e-6, obj.MetricName);
            end
        end

        function val = profileMetricValue(obj, prof, y, info, px, name)
            % Lengths are "Gaussian-sigma equivalents" in um: for a Gaussian cloud all four equal
            % sigma, so their ratios are shape diagnostics (Width is the most tail-sensitive,
            % QuantileWidth intermediate, IPRWidth density-weighted, CoreWidth ignores tails).
            p = prof .* info.win;
            N = sum(p);
            val = NaN;
            if name == "AtomNumber" % Loss / heating out of the ROI is itself an instability signature
                val = N;
                return
            end
            if N <= 0
                return
            end
            switch name
                case "Width" % rms width without clipping negative noise (clipping rectifies noise into a positive pedestal)
                    yc = sum(y .* p) / N;
                    val = sqrt(abs(sum((y - yc).^2 .* p) / N));
                case "QuantileWidth" % width of the central (1-2q) of atoms; tail noise only enters via the cumulative sum
                    val = info.sigmaQ;
                case "IPRWidth" % 1/IPR with the noise bias removed: <(p+n)^2> = p^2 + sigma^2 per pixel
                    denom = sum(p.^2) - nnz(info.win) * info.sigma^2;
                    if denom > 0
                        val = N^2 / denom * px * 1e6 / (2 * sqrt(pi)); % Gaussian: N^2/sum(p^2) = 2*sqrt(pi)*sigma/dy
                    end
                case "CoreWidth" % FWHM/2.355 of the densest feature
                    val = info.coreSigma;
                case "TailFraction" % fraction of atoms outside the tail window (successor of CentralAtomFraction)
                    [yc, hw] = obj.tailWindow(info);
                    val = localTailFraction(y, p, yc, hw);
                case "EscapeDistance" % fold the profile about the center: distance within which EscapeQuantile of the atoms lie
                    yc = obj.refCenter(info, obj.TailCenter); % packets leaving in +y and -y count alike
                    if isfinite(yc)
                        [ds, idx] = sort(abs(y - yc));
                        val = localQuantiles(ds, p(idx), obj.EscapeQuantile);
                    end
                case "Asymmetry" % (N(y > yc) - N(y < yc)) / N about the trap center; +1 = all atoms at larger y (lower in the AD image)
                    yc = obj.refCenter(info, "Trial"); % always scan-wide: a per-run median would give ~0 by construction
                    val = (sum(p(y > yc)) - sum(p(y < yc))) / N;
            end
        end

        function plotProfile(obj, runIdx, ax1, ax2)
            % Diagnostic for one run: shows what the profile metrics see (crop, background,
            % window, core) and the value of every profile metric. Use it to choose
            % BackgroundMethod / TransverseCrop / NoiseSigma before trusting a phase diagram.
            % Optional ax1 (image) / ax2 (profile) draw into existing axes (used by kpdExplorer);
            % otherwise a new figure is created.
            becExp = obj.BecExp;
            ad = becExp.Ad.AdData(:, :, runIdx);
            px = becExp.Acquisition.PixelSizeReal;
            [p, y, info] = obj.preprocessProfile(ad, px);
            [yc, hw] = obj.tailWindow(info); % uses scan references from the last refresh with a profile metric
            dy = px * 1e6;
            hasTail = isfinite(yc) && isfinite(hw);
            yTrap = obj.refCenter(info, "Trial"); % Asymmetry center
            yEsc = obj.refCenter(info, obj.TailCenter); % EscapeDistance center
            rEsc = obj.profileMetricValue(p, y, info, px, "EscapeDistance");
            green = [0 0.6 0];

            if nargin < 4
                fig = figure(Name = "KapitzaPhaseDiagram profile, run " + runIdx);
                tl = tiledlayout(fig, 1, 4, TileSpacing = "compact");
                ax1 = nexttile(tl);
                ax2 = nexttile(tl, [1 3]);
            else
                % cla leaves xline/yline (ConstantLine) objects behind -> delete them explicitly
                delete(findall([ax1, ax2], "-isa", "matlab.graphics.chart.decoration.ConstantLine"));
                cla(ax1);
                cla(ax2);
                legend(ax2, "off");
            end

            imagesc(ax1, ad);
            ax1.Colormap = becExp.Ad.Colormap;
            xline(ax1, info.cloudCols([1 end]) + [-0.5 0.5], "--w");
            if hasTail
                yline(ax1, (yc + [-hw hw]) / dy, "--m", LineWidth = 1.5); % image rows = y / dy
            end
            if obj.NoiseSigma > 0 && any(info.win)
                iw = find(info.win);
                yline(ax1, iw([1 end]), "-r");
            end
            if isfinite(yTrap)
                yline(ax1, yTrap / dy, "-", Color = green, LineWidth = 1.5);
            end
            if isfinite(rEsc)
                yline(ax1, (yEsc + [-rEsc rEsc]) / dy, "--", Color = green, LineWidth = 1.5);
            end
            title(ax1, "AD, cloud columns, windows");

            hold(ax2, "on")
            plot(ax2, y, info.profRaw, Color = [0.7 0.7 0.7], DisplayName = "raw");
            plot(ax2, y, p, "k", DisplayName = "after background");
            plot(ax2, y, info.ps, "b", LineWidth = 1.5, DisplayName = "smoothed (detection only)");
            yline(ax2, 0, ":", HandleVisibility = "off");
            if obj.NoiseSigma > 0
                yline(ax2, obj.NoiseSigma * info.sigma, "--r", DisplayName = "window threshold");
                iw = find(info.win);
                if ~isempty(iw)
                    xline(ax2, y(iw([1 end])), "-r", HandleVisibility = "off");
                end
            end
            if hasTail
                h = xline(ax2, yc + [-hw hw], "--m", LineWidth = 1.5, ...
                    DisplayName = "TailFraction window (" + obj.TailCenter + ")");
                h(2).HandleVisibility = "off";
            end
            if isfinite(yTrap)
                xline(ax2, yTrap, "-", Color = green, LineWidth = 1.5, DisplayName = "trap center (Asymmetry)");
            end
            if isfinite(rEsc)
                h = xline(ax2, yEsc + [-rEsc rEsc], "--", Color = green, LineWidth = 1.5, ...
                    DisplayName = "EscapeDistance (" + round(100 * obj.EscapeQuantile) + "% of atoms)");
                h(2).HandleVisibility = "off";
            end
            plot(ax2, info.yPeak, max(info.ps), "vm", MarkerFaceColor = "m", DisplayName = "CoreWidth peak");
            hold(ax2, "off")
            xlabel(ax2, "y (\mum)");
            ylabel(ax2, "atoms / pixel row");
            legend(ax2, Location = "best");
            vals = arrayfun(@(n) obj.profileMetricValue(p, y, info, px, n), obj.ProfileMetrics);
            title(ax2, "Run " + runIdx + ",  per-pixel noise \sigma = " + num2str(info.sigma, 3));
            subtitle(ax2, strjoin(obj.ProfileMetrics + " = " + compose("%.3g", vals), ",  "));
        end

        %% Calculation Helpers
        function ipr = computeIPR(~, adData)
            % 1. Sum over X to get 1D Y-axis column density
            onedData = squeeze(sum(adData, 2)); 
            nY = size(onedData, 1);
            
            % 2. Dynamically find the peak density position
            [~, peakIdx] = max(onedData);
            
            % 3. Apply a tight window (+/- 25 pixels) to mimic the old script's crop.
            % (51 pixels total width gives a baseline IPR of ~0.02)
            wd = max(1, peakIdx - 25) : min(nY, peakIdx + 25);
            croppedData = onedData(wd);
            
            % 4. Compute IPR strictly on the localized cloud
            % (No background subtraction needed, as empty space is removed)
            mass = sum(croppedData, 1);
            if mass == 0
                ipr = 0;
            else
                croppedData = croppedData ./ mass;
                ipr = squeeze(sum(croppedData.^2, 1));
            end
        end
        
        function ipr = computeIPR2(~, adData)
            onedData = squeeze(sum(adData, 2)); 
            onedData = onedData ./ sum(onedData, 1);
            ipr = squeeze(sum(onedData.^2, 1));
        end

        function frac = computeCentralAtomFraction(~, adData)
            onedData = squeeze(sum(adData, 2));
            nY = size(onedData, 1);
            
            % Dynamically find the peak density position instead of geometric center
            [~, peakIdx] = max(onedData);
            
            % Create window around peak (safely bounded by image edges)
            wd = max(1, peakIdx - 10) : min(nY, peakIdx + 10);
            
            % Compute fraction
            N_central = sum(onedData(wd), 1);
            N_total = sum(onedData, 1);
            
            frac = N_central / N_total; 
            if N_total == 0, frac = 0; end
        end

        function width = computeStDev(~, adData, pxsize)
            onedData = squeeze(sum(adData, 2));
            onedData = onedData ./ sum(onedData, 1);
            pos = pxsize * (1:size(onedData, 1))';
            meanpos = sum(pos .* onedData, 1) ./ sum(onedData, 1);
            var = sum(((pos - meanpos).^2) .* onedData, 1) ./ sum(onedData, 1);
            width = sqrt(squeeze(abs(var)));
        end
        %updated to handle negatives when normalizing
        function width = computeStDevWithBgSub(~, adData, px, noiseFloorPct)
            onedData = squeeze(sum(adData, 2));
            nPos = size(onedData, 1);
            
            edgeIdx = max(1, round(nPos * 0.10));
            edgeMask = false(nPos, 1);
            edgeMask([1:edgeIdx, nPos-edgeIdx+1:nPos]) = true;
            
            bgOffset = sum(onedData .* edgeMask, 1) / sum(edgeMask);
            onedData = onedData - bgOffset;
            
            % This step safely deletes both negative regions AND noise below the cutoff
            peakDensities = max(onedData, [], 1);
            onedData(onedData < noiseFloorPct .* peakDensities) = 0;
            
            mass = sum(onedData, 1);
            
            % Protect against completely blank/noisy images dividing by zero
            if mass == 0
                width = 0;
            else
                pos = px * (1:nPos)';
                meanpos = sum(pos .* onedData, 1) ./ mass;
                variance = sum(((pos - meanpos).^2) .* onedData, 1) ./ mass;
                width = sqrt(squeeze(abs(variance)));
            end
        end
        % new metrics to try: 
        function k = computeKurtosis(~, adData, px, noiseFloorPct)
            onedData = squeeze(sum(adData, 2));
            nPos = size(onedData, 1);
            
            % 1. Smooth slightly to kill single salt-and-pepper hot pixels
            onedData = smoothdata(onedData, 'gaussian', 3);
            
            % 2. Characterize background noise
            edgeIdx = max(1, round(nPos * 0.10));
            edgeMask = false(nPos, 1); 
            edgeMask([1:edgeIdx, nPos-edgeIdx+1:nPos]) = true;
            
            bgMean = sum(onedData .* edgeMask, 1) / sum(edgeMask);
            bgStd = std(onedData(edgeMask));
            
            % Subtract background
            onedData = onedData - bgMean;
            
            % 3. Strict Thresholding (Max of 3-sigma OR User % Cutoff)
            peakDensities = max(onedData, [], 1);
            threshold = max(3 * bgStd, noiseFloorPct .* peakDensities);
            onedData(onedData < threshold) = 0;
            
            mass = sum(onedData, 1);
            if mass == 0
                k = 0; 
                return; 
            end
            
            pos = px * (1:nPos)';
            meanpos = sum(pos .* onedData, 1) ./ mass;
            variance = sum(((pos - meanpos).^2) .* onedData, 1) ./ mass;
            if variance == 0
                k = 0; 
                return; 
            end
            
            % Calculate 4th moment
            moment4 = sum(((pos - meanpos).^4) .* onedData, 1) ./ mass;
            k = (moment4 / (variance^2)) - 3; % Excess kurtosis
        end
        function vis = computeVisibility(~, adData)
            onedData = squeeze(sum(adData, 2));
            
            % Smooth slightly to prevent camera salt/pepper noise from creating false peaks
            onedData = smoothdata(onedData, 'gaussian', 5);
            
            nPos = length(onedData);
            bgOffset = mean(onedData([1:max(1, round(nPos*0.1)), min(nPos, round(nPos*0.9)):nPos]));
            onedData = onedData - bgOffset;
            onedData(onedData < 0) = 0;
            
            % Find peaks with minimum spacing (e.g., 20 pixels) and a threshold
            [pks, locs] = findpeaks(onedData, 'MinPeakProminence', max(onedData)*0.1, 'MinPeakDistance', 20);
            
            if length(pks) < 2
                vis = 0; % No side fringes detected, it's just a blob
            else
                % Sort by peak height
                [~, sortIdx] = sort(pks, 'descend');
                loc1 = locs(sortIdx(1));
                loc2 = locs(sortIdx(2));
                
                % Limit search to the lowest valley specifically between the two highest peaks
                idxMin = min(loc1, loc2);
                idxMax = max(loc1, loc2);
                
                valley = min(onedData(idxMin:idxMax));
                I_max = (onedData(loc1) + onedData(loc2)) / 2;
                I_min = valley;
                
                vis = (I_max - I_min) / (I_max + I_min);
            end
        end

        function fPower = computeFFTPower(~, adData)
            onedData = squeeze(sum(adData, 2));
            nPos = size(onedData, 1);
            
            bgOffset = mean(onedData([1:max(1, round(nPos*0.1)), min(nPos, round(nPos*0.9)):nPos]));
            onedData = onedData - bgOffset;
            onedData(onedData < 0) = 0;
            
            mass = sum(onedData);
            if mass == 0, fPower = 0; return; end
            
            % Normalize so mass fluctuations don't skew the FFT amplitude
            onedData = onedData / mass;
            
            % Compute Power Spectrum
            fftData = fft(onedData);
            powerSpec = abs(fftData).^2;
            
            % Discard DC component offset and the very low frequencies (the broad Gaussian envelope)
            % Bins 1-5 represent the 'macro' cloud shape. Real diffraction orders will be higher frequency.
            powerSpec(1:5) = 0; 
            
            % Focus on the single-sided band up to Nyquist limit
            halfSpec = powerSpec(1:floor(nPos/2));
            fPower = max(halfSpec);
        end

        function Omega = kpClassicalBoundary(~, alpha, idx)
            switch idx
                case 1
                    Omega = alpha / sqrt(2);
                case 2
                    Omega = 0.126491 * sqrt(-250. + 139. * alpha);
                case 3
                    Omega = 0.126491 * sqrt(250. + 139. * alpha);
                otherwise
                    Omega = zeros(size(alpha));
            end
        end

        function alpha = kpClassicalBoundaryInverse(~, Omega, idx)
            % Inverse of kpClassicalBoundary, used for 1D scans where Omega is fixed
            % and we need to solve for the alpha crossing point(s).
            switch idx
                case 1
                    alpha = Omega * sqrt(2);
                case 2
                    alpha = ((Omega / 0.126491).^2 + 250) / 139;
                case 3
                    alpha = ((Omega / 0.126491).^2 - 250) / 139;
                otherwise
                    alpha = NaN(size(Omega));
            end
        end

        function refresh(obj)
            obj.initialize;
            for runIdx = 1:obj.BecExp.NCompletedRun
                obj.updateData(runIdx);
            end
            obj.updateFigure(obj.BecExp.NCompletedRun);
        end
    end
end

function yq = localQuantiles(y, p, qs)
    % Positions where the cumulative atom fraction first reaches each qs (linear interpolation;
    % first crossing because the cumulative sum is not monotonic with noise).
    yq = NaN(size(qs));
    N = sum(p);
    if N <= 0, return; end
    c = cumsum(p) / N;
    for k = 1:numel(qs)
        i = find(c >= qs(k), 1);
        if i == 1
            yq(k) = y(1);
        else
            yq(k) = y(i-1) + (qs(k) - c(i-1)) / (c(i) - c(i-1)) * (y(i) - y(i-1));
        end
    end
end

function tf = localTailFraction(y, p, yc, hw)
    % Fraction of atoms outside |y - yc| <= hw (NaN if undefined).
    tf = NaN;
    N = sum(p);
    if N > 0 && isfinite(yc) && isfinite(hw)
        tf = 1 - sum(p(abs(y - yc) <= hw)) / N;
    end
end

function [lo, hi] = localHalfMax(v, i0)
    % Fractional indices where v drops below v(i0)/2 on either side of i0 (linear interpolation).
    h = v(i0) / 2;
    n = numel(v);
    i = find(v(1:i0) < h, 1, "last");
    if isempty(i), lo = 1; else, lo = i + (h - v(i)) / (v(i+1) - v(i)); end
    j = find(v(i0:n) < h, 1, "first") + i0 - 1;
    if isempty(j), hi = n; else, hi = j - 1 + (v(j-1) - h) / (v(j-1) - v(j)); end
end

function s = localLatexEscape(s)
    % Escape characters LaTeX treats specially so raw variable/unit names
    % (e.g. "hw_KPModFreq") render literally instead of triggering math-mode
    % syntax such as subscripting on "_".
    s = string(s);
    if strlength(s) == 0
        return
    end
    s = strrep(s,"\","\textbackslash ");
    s = strrep(s,"_","\_");
    s = strrep(s,"%","\%");
    s = strrep(s,"&","\&");
    s = strrep(s,"#","\#");
    s = strrep(s,"$","\$");
end