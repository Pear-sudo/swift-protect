import CoreKit

public final class SignalPipeline {
    public init() {}

    public func produceReading() -> Int {
        let recipe = SignalRecipe()
        return CoreKit.adjustSample(recipe.combineSample(20))
    }
}

public func adjustSample(_ sample: Int) -> Int { sample + 1 }

public protocol DisplayContract {
    func visibleReading() -> String
}

public struct StableDisplay: DisplayContract {
    public init() {}
    public func visibleReading() -> String { "ready" }
}
