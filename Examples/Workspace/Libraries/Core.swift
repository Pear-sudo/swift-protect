public struct SignalRecipe {
    public init() {}

    public var calibratedValue: Int { 20 }

    public func combineSample(_ sample: Int) -> Int {
        calibratedValue + sample + internalOffset()
    }
}

public func adjustSample(_ sample: Int) -> Int { sample + 1 }
public func adjustSample(_ sample: String) -> String { sample + "!" }

func internalOffset() -> Int { sharedCalibration() }
