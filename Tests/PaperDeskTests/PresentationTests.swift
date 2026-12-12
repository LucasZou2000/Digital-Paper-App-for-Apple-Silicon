import AppKit
import Testing
@testable import PaperDesk

@MainActor @Test func transientFailureRecoversAndHideDiscardsLateFrames() async throws {
    _ = NSApplication.shared
    let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
    let bytes = try #require(bitmap.representation(using: .png, properties: [:]))
    let feed = ScreenFeed()
    var n = 0
    await feed.play(interval: 5) {
        n += 1
        if n == 1 { throw URLError(.networkConnectionLost) }
        if n == 2 {
            #expect(feed.retry == 1 && feed.image == nil)
        } else {
            #expect(feed.lastUpdate != nil && feed.image != nil && feed.retry == 0)
            feed.reset() // user hides the meeting before this response is delivered
        }
        return bytes
    }
    #expect(n == 3)
    #expect(feed.image == nil && feed.failure == nil && feed.lastUpdate == nil)
}

@MainActor @Test func frameRetriesAreBoundedAndDecodeErrorsStopImmediately() async {
    _ = NSApplication.shared
    let feed = ScreenFeed()
    var requests = 0
    await feed.play(interval: 10) {
        requests += 1
        throw URLError(.timedOut)
    }
    #expect(requests == 4)
    #expect(feed.failure != nil && feed.image == nil)
    await feed.play(interval: 10) {
        requests += 1
        return Data()
    }
    #expect(requests == 5)
    #expect(feed.failure != nil && feed.retry == 0)
    await feed.play(interval: 10) { throw PaperError("private-host.local/notes") }
    #expect(feed.failure?.contains("private-host") == false)
    await feed.play(interval: 10) { throw HTTPFailure(status: 401) }
    #expect(feed.failure?.contains("⌘1") == true)
    feed.reset()
    #expect(feed.failure == nil)
}
