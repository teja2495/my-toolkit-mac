import Foundation

/// Maps room light to monitor brightness.
enum MonitorBrightnessCurve {
    /// Sorted by lux.
    private static let points: [(lux: Double, level: Double)] = [
        (0, 0.05), (10, 0.15), (50, 0.30), (200, 0.50), (500, 0.70), (1000, 0.90), (2000, 1.0)
    ]

    static func level(forLux lux: Double) -> Double {
        guard let upper = points.firstIndex(where: { $0.lux >= lux }) else { return 1 }
        guard upper > 0 else { return points[0].level }
        let a = points[upper - 1]
        let b = points[upper]
        // Eyes respond to light roughly logarithmically, so interpolate on a log scale.
        let fraction = (log10(lux + 1) - log10(a.lux + 1)) / (log10(b.lux + 1) - log10(a.lux + 1))
        return a.level + (b.level - a.level) * fraction
    }
}

/// Sets the external monitor's brightness from the room light once each time it's connected.
@MainActor
final class MonitorAutoBrightness {
    /// Displays can drop out briefly when waking; only a longer absence counts as a disconnect.
    private static let disconnectDelay: TimeInterval = 3

    private let readLux: () -> Double?
    private let currentLevel: () -> Double?
    private let setLevel: (Double) -> Void

    private var isRunning = false
    private var isConnected = false
    /// A monitor was connected and its brightness still has to be set.
    private var needsLevel = false
    private var appliedLevel: Double?
    private var disconnectWork: DispatchWorkItem?

    init(
        readLux: @escaping () -> Double?,
        currentLevel: @escaping () -> Double?,
        setLevel: @escaping (Double) -> Void
    ) {
        self.readLux = readLux
        self.currentLevel = currentLevel
        self.setLevel = setLevel
    }

    /// `isConnected` is whether a monitor is already connected. That isn't a new connection, so its
    /// brightness is left alone unless `setsLevelNow` is true.
    func start(isConnected: Bool, setsLevelNow: Bool) {
        guard !isRunning else { return }
        isRunning = true
        self.isConnected = isConnected
        needsLevel = isConnected && setsLevelNow
    }

    func stop() {
        isRunning = false
        needsLevel = false
        appliedLevel = nil
        disconnectWork?.cancel()
        disconnectWork = nil
    }

    /// Call when displays change.
    func connectionChanged(isConnected nowConnected: Bool) {
        guard isRunning else { return }
        if nowConnected {
            disconnectWork?.cancel()
            disconnectWork = nil
            guard !isConnected else { return }
            isConnected = true
            needsLevel = true
        } else if isConnected, disconnectWork == nil {
            let work = DispatchWorkItem { [weak self] in
                self?.disconnectWork = nil
                self?.isConnected = false
                self?.needsLevel = false
                self?.appliedLevel = nil
            }
            disconnectWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.disconnectDelay, execute: work)
        }
    }

    /// Call when the monitor has answered and can be controlled.
    func monitorIsReady() {
        guard isRunning, needsLevel, currentLevel() != nil else { return }
        needsLevel = false
        // With no reading, such as with the lid closed, the monitor keeps its own level.
        guard let lux = readLux() else { return }
        let level = MonitorBrightnessCurve.level(forLux: lux)
        appliedLevel = level
        setLevel(level)
        // A monitor that's still starting up can ignore the first change.
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            guard let self, let level = self.appliedLevel else { return }
            self.appliedLevel = nil
            self.setLevel(level)
        }
    }

    /// Call when the brightness keys change the monitor, so a connection in progress doesn't undo it.
    func userChangedLevel() {
        guard isRunning else { return }
        needsLevel = false
        appliedLevel = nil
    }
}
