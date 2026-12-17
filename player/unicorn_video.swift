import Foundation
import AVFoundation
import CoreVideo
import CoreMedia
import QuartzCore

final class UnicornVideo {
    private let decoder: OpaquePointer
    private let lock = NSCondition()

    private var frames:
        [(Double, CVPixelBuffer)] = []

    private var stopped = false
    private var seekRequest: Double?
    private var generation = 0
    private var lastClock: Double?
    private var eof = false

    private var displayed = 0
    private var reportTime = CACurrentMediaTime()

    init?(url: URL, force: Bool) {
        guard let handle = url.path.withCString({
            uvr_open($0, force ? 1 : 0)
        }) else {
            return nil
        }

        decoder = handle

        DispatchQueue.global(
            qos: .userInitiated
        ).async { [self] in
            decodeLoop()
        }
    }

    private func decodeLoop() {
        defer { uvr_close(decoder) }

        var discardBefore = -Double.infinity

        while true {
            lock.lock()

            while !stopped &&
                seekRequest == nil &&
                (frames.count >= 6 || eof) {
                lock.wait()
            }

            if stopped {
                lock.unlock()
                return
            }

            let request = seekRequest
            seekRequest = nil

            let token = generation

            lock.unlock()

            if let request {
                let r = uvr_seek(decoder, request)

                discardBefore =
                    r >= 0 ? request - 0.1
                           : -Double.infinity

                print("[libav] seek \(request), result=\(r)")
            }

            var pts = 0.0

            let pb = uvr_next(decoder, &pts)

            lock.lock()

            if stopped {
                lock.unlock()
                return
            }

            if token == generation {
                if let pb {
                    if pts >= discardBefore {
                        frames.append((pts, pb))
                        discardBefore =
                            -Double.infinity
                    }
                } else {
                    eof = true
                    print("[libav] end/error")
                }
            }

            lock.unlock()
        }
    }

    func frame(at time: Double) -> CVPixelBuffer? {
        guard time.isFinite else { return nil }

        lock.lock()
        defer { lock.unlock() }

        if stopped { return nil }

        if let last = lastClock {
            if time < last - 0.1 ||
               time > last + 0.8 {
                requestSeek(time)
            }
        } else if time > 0.8 {
            requestSeek(time)
        }

        lastClock = time

        var result: CVPixelBuffer?

        while let f = frames.first,
              f.0 <= time + 0.008 {
            result = frames.removeFirst().1
        }

        if result != nil {
            displayed += 1
            lock.signal()
        }

        let now = CACurrentMediaTime()

        if now - reportTime >= 2 {
            let fps =
                Double(displayed) /
                (now - reportTime)

            print(
                "[libav] videoFPS=\(fps) " +
                "queue=\(frames.count)"
            )

            displayed = 0
            reportTime = now
        }

        return result
    }

    private func requestSeek(_ time: Double) {
        frames.removeAll()
        eof = false
        generation += 1
        seekRequest = max(0, time)

        lock.broadcast()
    }

    func stop() {
        lock.lock()

        stopped = true
        frames.removeAll()

        lock.broadcast()
        lock.unlock()
    }
}
