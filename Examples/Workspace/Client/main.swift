import CoreKit
import LayerKit

private func renderOutput() -> String {
    let message = "測定 " + CoreKit.adjustSample("ok")
    return "\(message) \(LayerKit.adjustSample(SignalPipeline().produceReading()))"
}

print(renderOutput())
