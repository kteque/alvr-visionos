//
//  EventHandler.swift
//
// ALVR client framework glue code, this thread is basically
// always running and includes a self-managing watchdog to
// ensure it is always running.
//
// Other notable things include:
// - mDNS/Bonjour management (handleMdnsBroadcasts)
// - Connection flavor text and versioning info for Entry UI
// - The main event thread (handleAlvrEvents)
//

import Foundation
import Metal
import VideoToolbox
import Combine
import AVKit
import Foundation
import Network
import UIKit

final class OutgoingWorker {
    private var currentIdxLock = NSCondition()
    private var condition = [NSCondition(), NSCondition(), NSCondition()]
    private var pendingWork: [(() -> Void)?] = [nil, nil, nil]
    private var shouldStop = false
    private var outgoingThreads: [Thread?] = [nil, nil, nil]
    private var currentIdx: Int = 0
    private var name: String = ""

    init(_ name: String = "") {
        self.name = name
        restartWorkers()
    }

    func enqueue(_ work: @escaping () -> Void) {
        currentIdxLock.lock()
        
        if shouldStop {
            restartWorkers()
        }
        
        condition[currentIdx].lock()
        pendingWork[currentIdx] = work
        condition[currentIdx].signal()
        condition[currentIdx].unlock()
        
        currentIdx = (currentIdx + 1) % 3
        currentIdxLock.unlock()
    }

    private func threadMain(_ idx: Int) {
        print((Thread.current.name ?? "OutgoingWorker Unknown") + " starting.")
        condition[idx].lock()
        while !shouldStop {
            while pendingWork[idx] == nil {
                condition[idx].wait()
                if shouldStop {
                    break
                }
            }
            let work = pendingWork[idx]!
            pendingWork[idx] = nil
            condition[idx].unlock()

            work()

            condition[idx].lock()
        }
        print((Thread.current.name ?? "OutgoingWorker Unknown") + " stopped.")
        condition[idx].unlock()
    }
    
    func stopWorkers() {
        print("Stopping all OutgoingWorkers.")
        currentIdxLock.lock()
        shouldStop = true
        for i in 0..<3 {
            outgoingThreads[i]?.cancel()
        }
        currentIdxLock.unlock()
    }
    
    func restartWorkers() {
        print("Starting all OutgoingWorkers.")
        currentIdxLock.lock()
        // Conditions and the stop flag first, threads second: a worker that started before its condition was replaced
        // waited on the old one forever, and every send queued to its slot was lost (ThreadSanitizer, protocol harness).
        for i in 0..<3 {
            pendingWork[i] = nil
            condition[i] = NSCondition()
        }
        shouldStop = false
        for i in 0..<3 {
            outgoingThreads[i] = Thread {
                self.threadMain(i)
            }
            outgoingThreads[i]?.qualityOfService = .userInteractive
            outgoingThreads[i]?.name = self.name + " " + String(i)
            outgoingThreads[i]?.start()
        }
        currentIdxLock.unlock()
    }
}

/// Plays a looping buffer of digital silence while the app holds a stream with the headset off ("Stream audio when headset
/// removed"). visionOS keeps an app with UIBackgroundModes=audio running only while its audio session is producing output; the
/// game's own audio stops when the game is quiet (pause menu, loading), and the app could then be suspended with the link up.
/// Silence keeps the session producing output. Main thread only. Mixes with the game audio (mixWithOthers is set on the session).
final class SilentAudioKeepAlive {
    static let shared = SilentAudioKeepAlive()
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private var attached = false
    private(set) var running = false

    func start() {
        if running && engine.isRunning { return }
        let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
        if !attached {
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: format)
            attached = true
        }
        // one second of zeros, looped without a gap
        let frames = AVAudioFrameCount(format.sampleRate)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return }
        buffer.frameLength = frames  // a fresh buffer is zero-filled
        do {
            try engine.start()
            player.scheduleBuffer(buffer, at: nil, options: .loops, completionHandler: nil)
            player.play()
            running = true
            EventHandler.shared.streamLog("silent audio keep-alive started")
        } catch {
            running = false
            EventHandler.shared.streamLog("silent audio keep-alive failed to start: \(error)")
        }
    }

    func stop() {
        guard running else { return }
        player.stop()
        engine.stop()
        running = false
        EventHandler.shared.streamLog("silent audio keep-alive stopped")
    }
}

class EventHandler: ObservableObject {
    static let shared = EventHandler()

    var outgoingWorker : OutgoingWorker = OutgoingWorker("Outgoing Data")
    var trackingWorker : OutgoingWorker = OutgoingWorker("Tracking Worker")
    var eventsThread : Thread?
    var eventsWatchThread : Thread?
        
    var alvrInitialized = false
    var streamingActive = false
    /// Set by the UI: leave the immersive space and show the Entry window (the link has been gone for a while).
    var onLeaveStream: (() -> Void)? = nil
    /// Seconds without a stream (client_core ended it: dead link, streamer gone) before the client leaves the immersive space for the
    /// Entry window, to show that something is wrong. Until then it stays where it is: client_core keeps listening and the stream
    /// resumes by itself when the streamer is back (a blip, a streamer restart, a Wi-Fi roam never throws the wearer out).
    static let leaveStreamAfter = 60.0
    /// when the stream ended while the immersive space was open (nil while streaming or outside the space); event thread only
    var streamLostSince: Double? = nil
    /// the render loop must end without alvr_pause() or exit(0): this is the app leaving on its own, the core keeps listening
    var leaveRequested = false
    /// The hold state below is written by the main queue (exitIfBackgrounded) and the render thread (the layer's end), and read by the
    /// events thread (the decoder watchdog, the keyframe nudge, StreamingStarted) and client_core's video thread (handleNals): one lock
    /// for all of it. They were plain variables before, and the watchdog could see "not held" before the clocks were refreshed.
    private let holdLock = NSLock()
    private var holdHeld = false
    private var holdResumeAfter = false
    /// since when a decoded picture can be expected again (the return from a hold): the decoder watchdog counts from here at the earliest
    private var holdDecodeEligibleSince = 0.0
    /// back from a hold with no stream (the link ended while the headset was off): the re-entry runs when the stream starts
    private var holdReturnPending = false
    /// The headset is off (visionOS put the app in the background) and the app stays for the wearer's return: with a stream up the
    /// connection, the game audio and the tracking keep-alive go on, no picture is decoded or drawn; when the link ends during the hold
    /// the app stays as well (client_core keeps listening for the streamer). Main thread sets it (exitIfBackgrounded), any thread reads it.
    var heldInBackground: Bool {
        holdLock.lock(); defer { holdLock.unlock() }
        return holdHeld
    }
    /// The hold begins: true if it was not held before.
    private func beginHold() -> Bool {
        holdLock.lock(); defer { holdLock.unlock() }
        if holdHeld { return false }
        holdHeld = true
        return true
    }
    /// The hold ends (the app is active again): true if it was held. The decoder watchdog's window starts over in the same step, so no
    /// thread can see "not held" with the old clocks (the 30 s rule fired a millisecond after the return, protocol harness bg_video_34s).
    private func endHold(_ now: Double) -> Bool {
        holdLock.lock(); defer { holdLock.unlock() }
        if !holdHeld { return false }
        holdHeld = false
        holdDecodeEligibleSince = now
        return true
    }
    /// Events thread: the hold flag and the start of the watchdog's window, read together.
    private func decodeWatchState() -> (held: Bool, eligibleSince: Double) {
        holdLock.lock(); defer { holdLock.unlock() }
        return (holdHeld, holdDecodeEligibleSince)
    }
    private func setReturnPending(_ on: Bool) {
        holdLock.lock(); holdReturnPending = on; holdLock.unlock()
    }
    /// True once per pending return, and only while the app is not held again (a stream that starts during a hold changes nothing:
    /// the next return finds it up).
    private func takeReturnPending() -> Bool {
        holdLock.lock(); defer { holdLock.unlock() }
        if !holdReturnPending || holdHeld { return false }
        holdReturnPending = false
        return true
    }
    /// The "Stream audio when headset removed" switch (GlobalSettings.streamAudioWhenHeadsetOff, set by the UI): off = the app leaves
    /// when it goes to the background, as before 1.3.11.
    var holdStreamWhenHeadsetOff = true
    /// The layer ended while the app was held: when the headset is back, the app re-enters the immersive space by itself
    /// (set by the render thread, taken by the main queue)
    var resumeAfterHold: Bool {
        get { holdLock.lock(); defer { holdLock.unlock() }; return holdResumeAfter }
        set { holdLock.lock(); holdResumeAfter = newValue; holdLock.unlock() }
    }
    private func takeResumeAfterHold() -> Bool {
        holdLock.lock(); defer { holdLock.unlock() }
        let was = holdResumeAfter
        holdResumeAfter = false
        return was
    }
    /// The space is opened again on purpose (the layer stayed paused after a hold): the render loop ends without alvr_pause() or exit(0)
    var reenterRequested = false
    var backgroundHoldStart = 0.0
    /// Longest time a held stream is kept with the headset off or the app out of sight (a bound, not a setting): the PC keeps
    /// playing the game for this long, then the app leaves as it always did.
    nonisolated(unsafe) static var backgroundHoldMax = 30.0 * 60.0  // var only for the protocol harness
    /// Set by the UI: open the immersive space again after a hold that ended it.
    var onResumeStream: (() -> Void)? = nil
    
    
    @Published var connectionState: ConnectionState = .disconnected
    @Published var hostname: String = ""
    @Published var IP: String = ""
    @Published var alvrVersion: String = ""
    @Published var hostAlvrVersion: String = ""
    @Published var connectionFlavorText: String = ""
    
    var hostAlvrMajor = 20
    var hostAlvrMinor = 11
    var hostAlvrRevision = 0
    
    var renderStarted = false
    
    var inputRunning = false
    var vtDecompressionSession:VTDecompressionSession? = nil
    var videoFormat:CMFormatDescription? = nil
    var currentCodec: Int = -1
    var av1InstantiatedForReal = false
    var frameQueueLock = NSObject()

    var frameQueue = [QueuedFrame]()
    var frameQueueLastTimestamp: UInt64 = 0
    /// After a stall (a display rate switch, a slow frame) the queue holds 2 and arrivals match the display rate, so it never drains and
    /// every tick shows a frame a period older than it has to be. With this on, a pick that finds 2 queued frames shows the newer and
    /// discards the older (the queue never stays above 1 for long); a steady stream does not reach it.
    static var catchUpPick = false
    var catchUpDrops = 0         // frames discarded by that rule or the target pick (read under frameQueueLock; the va_ticks "drops")
    /// Target pick (since AirFrameXR 1.5.1): when two or more frames are queued, show the one meant for this tick rather than the oldest. A
    /// frame's timestamp is the presentation time of the tick its tracking sample came from, so its distance to the tick being drawn is a
    /// whole number of periods. The pipeline's own distance L is the 10th percentile of the last 64 shown (a low percentile, not the minimum:
    /// one fast frame must not make on-time frames look late, the 1.3.8 catch-up's cost; a standing frame puts whole runs at L + 1, not
    /// single frames). Among the queued frames that are not early (distance >= L) the newest is shown and the older ones, whose tick has
    /// passed, are dropped. A lone frame is shown whatever its distance (nothing is ever held back), and with every queued frame early the
    /// oldest goes first. Measured on the headset (2026-11-26, the frame timing campaign, AirFrameXR docs/PLAN_E2E_FRAME_TIMING.md 10.3):
    /// with generation on, a second frame stood in this queue for 40 to 61 % of the frames, a period of latency each; the target pick
    /// takes the decoded frame's wait from about 10 to 5 ms, for 15 dropped frames per 1000 against 8. Render thread only.
    private var targetDist = [UInt64](repeating: 0, count: 64)
    private var targetScratch = [UInt64](repeating: 0, count: 64)
    private var targetDistN = 0
    private func targetLowDist() -> UInt64? {
        let n = min(targetDistN, targetDist.count)
        if n < 20 { return nil }
        for i in 0..<n { targetScratch[i] = targetDist[i] }
        targetScratch[0..<n].sort()   // in place, preallocated
        return targetScratch[n / 10]
    }

    // Display-tick counters for the streamer's "headset repeated" figure (AirFrameXR docs/MEASUREMENT_FIX_LOG.md): one count per render tick
    // while streaming, what that tick showed. Written by the render thread only (plain integers, no lock, no allocation); the window is
    // sent as one `va_ticks` line every 10 s through the client log, the same line the Quest client sends. A tick that showed the same frame
    // again (a resubmit after visionOS skipped one, a reprojected last frame, or nothing) is a "repeat" for the host. Counted in
    // pollFrameForDisplay, which is the pick of every tick.
    var tickFresh = 0, tickResubmit = 0, tickReprojected = 0, tickNone = 0
    var tickWindowStart = 0.0
    var queueOverflowDrops = 0   // frames the decoder output dropped because the queue was full (written under frameQueueLock)
    private var tickDropsReported = 0

    /// Render thread, once per tick after the pick: sends the window when 10 s have passed.
    func reportTicksIfDue(streaming: Bool) {
        let now = CACurrentMediaTime()
        if !streaming {
            tickFresh = 0; tickResubmit = 0; tickReprojected = 0; tickNone = 0; tickWindowStart = 0
            return
        }
        if tickWindowStart == 0 { tickWindowStart = now; return }
        let dt = now - tickWindowStart
        if dt < 10 { return }
        let ticks = tickFresh + tickResubmit + tickReprojected + tickNone
        objc_sync_enter(frameQueueLock)
        let drops = queueOverflowDrops + catchUpDrops
        objc_sync_exit(frameQueueLock)
        let line = String(format: "va_ticks {\"v\":1,\"client\":\"visionos\",\"t\":%.2f,\"ticks\":%d,\"fresh\":%d,\"resubmit\":%d,\"reprojected\":%d,\"none\":%d,\"drops\":%d}",
                          dt, ticks, tickFresh, tickResubmit, tickReprojected, tickNone, drops - tickDropsReported)
        tickDropsReported = drops
        tickFresh = 0; tickResubmit = 0; tickReprojected = 0; tickNone = 0; tickWindowStart = now
        line.withCString { alvr_log(UInt8(ALVR_LOG_LEVEL_ERROR.rawValue), $0) }   // errors are what the client forwards to the streamer's log
    }
    var frameQueueLastImageBuffer: CVImageBuffer? = nil
    var lastQueuedFrame: QueuedFrame? = nil
    var lastQueuedFramePose: simd_float4x4? = nil
    var lastRequestedTimestamp: UInt64 = 0
    var lastSubmittedTimestamp: UInt64 = 0
    /// the parameter sets the current decoder session was built from (the streamer re-sends them with every IDR; a change
    /// means a new stream configuration and needs a new session)
    var decoderConfigBytes: [UInt8]? = nil
    var consecutiveDecodeErrors = 0
    var decoderRebuildPending = false
    var backgroundSince: Double = 0
    /// a stream was up when the app went to the background, or came up since (main thread only, with backgroundSince): what makes the
    /// app stay for the wearer's return. It outlives the stream: a link that ends with the headset off must not close the app.
    var backgroundWithStream = false
    var lastIpd: Float = -1
    /// AirFrameXR 1.4 (docs/FOV_CONTRACT_PLAN.md in the AirFrameXR repo): the box the streamer chose for this connection, per eye, in the order of the
    /// declared tangents (left, right, up, down), the PC's numbers (after the canted views are circumscribed). nil = none sent (an older streamer): the
    /// client declares the compositor's whole frustum. The bump of the serial makes the renderer declare again. Ported from the 1.4 research line (1ce5bb4).
    var headsetViewTangents: [simd_float4]? = nil
    var headsetViewSerial = 0
    /// the streamer's sharpening switch for the video pass (AMD FidelityFX CAS on the magnified luma); off without a streamer message
    var sharpenEnabled = false
    private let headsetViewLock = NSLock()

    /// `{"airframexr":1,"view":{"left":[outer,inner,upper,lower],"right":[...]},"sharpen":true}` over ServerControlPacket::Reserved (resent about once a
    /// second while streaming); anything else is ignored.
    func applyReservedMessage(_ text: String) {
        guard let data = text.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (root["airframexr"] as? NSNumber)?.intValue == 1 else { return }
        var view: [simd_float4]? = nil
        if let v = root["view"] as? [String: Any],
           let l = (v["left"] as? [NSNumber])?.map({ $0.floatValue }), l.count == 4,
           let r = (v["right"] as? [NSNumber])?.map({ $0.floatValue }), r.count == 4,
           (l + r).allSatisfy({ $0.isFinite && $0 > 0.05 }) {
            // the left eye's outer edge is its left one; the right eye's outer edge is its right one
            view = [simd_float4(l[0], l[1], l[2], l[3]), simd_float4(r[1], r[0], r[2], r[3])]
        }
        let sharpen = (root["sharpen"] as? Bool) ?? false
        if setHeadsetView(view, sharpen: sharpen) {
            let desc = view.map { "L \($0[0]) R \($0[1])" } ?? "none"
            "[view] streamer box: \(desc), sharpen \(sharpen)".withCString { alvr_log(UInt8(ALVR_LOG_LEVEL_ERROR.rawValue), $0) }   // error level: the only level the streamer logs while streaming
        }
    }

    /// true when something changed
    @discardableResult
    func setHeadsetView(_ view: [simd_float4]?, sharpen: Bool = false) -> Bool {
        headsetViewLock.lock(); defer { headsetViewLock.unlock() }
        let same = (view == nil && headsetViewTangents == nil) || (view != nil && headsetViewTangents != nil && view! == headsetViewTangents!)
        if same && sharpen == sharpenEnabled { return false }
        if !same { headsetViewTangents = view; headsetViewSerial += 1 }
        sharpenEnabled = sharpen
        return true
    }
    /// The (horizontal, vertical) FoV scale last declared to the streamer.
    var lastFovScale = simd_float2(1, 1)
    var viewTransforms: [simd_float4x4] = [matrix_identity_float4x4, matrix_identity_float4x4]
    var viewFovs: [AlvrFov] = [AlvrFov(left: -1.0471973, right: 0.7853982, up: 0.7853982, down: -0.8726632), AlvrFov(left: -0.7853982, right: 1.0471973, up: 0.7853982, down: -0.8726632)]
    var sentViewTangents: [simd_float4] = [simd_float4(1.73205, 1.0, 1.0, 1.19175), simd_float4(1.0, 1.73205, 1.0, 1.19175)]
    var realViewTangents: [simd_float4] = [simd_float4(1.73205, 1.0, 1.0, 1.19175), simd_float4(1.0, 1.73205, 1.0, 1.19175)]

    var framesSinceLastIDR:Int = 0
    var framesSinceLastDecode:Int = 0

    var streamEvent: AlvrEvent? = nil
    
    var framesRendered:Int = 0
    var totalFramesRendered:Int = 0
    var eventHeartbeat:Int = 0
    var lastEventHeartbeat:Int = -1
    
    var timeLastSentPeriodicUpdatedValues: Double = 0.0
    var timeLastSentMdnsBroadcast: Double = 0.0
    var timeLastCheckedBackgrounded: Double = 0.0
    var timeLastAlvrEvent: Double = 0.0
    var timeLastFrameGot: Double = 0.0
    /// when client_core last handed us a NAL (only handleNals writes it; timeLastFrameGot is also reset by the IDR nudge)
    var timeLastNalArrived: Double = 0.0
    var timeLastFrameSent: Double = 0.0
    var timeLastFrameDecoded: Double = 0.0
    var numberOfEventThreadRestarts: Int = 0
    var mdnsListener: NWListener? = nil
    var mdnsListenerRegistered = false
    
    var stutterSampleStart = 0.0
    var stutterEventsCounted = 0
    var lastStutterTime = 0.0
    var audioIsOff = false
    var needsEncoderReset = true
    /// The encoding gamma the app asks the streamer for at the handshake (ALVR uses it unless the server overrides it; the app then decodes with whatever was negotiated, `encodingGamma`).
    /// 1.2 is the value AVP users report as the best (1.5 up to 1.3.5); the PC side keeps its own display gamma on top, independent of this one.
    static let preferredEncodingGamma: Float = 1.2
    var encodingGamma: Float = 1.0
    /// The rate the streamer negotiated for this stream (`refresh_rate_hint` of the StreamingStarted event). Becomes `refreshRate` unless the
    /// app's Stream FPS setting names a number (VideoHandler.applyRefreshRate then asks the display for 100 Hz when this is 90). nil before the first stream.
    var negotiatedRefreshRate: Float? = nil

    /// The client's stream rate: a number in the Stream FPS setting wins, then the negotiated rate, then the device default.
    static func effectiveRefreshRate(setting: String, negotiated: Float?, deviceDefault: Float) -> Float {
        if let n = Float(setting), n > 0 { return n }
        if let r = negotiated, r >= 24, r <= 240 { return r }
        return deviceDefault
    }
    var enableHdr = false
    
    init() {}
    
    func initializeAlvr() {
        fixAudioForDirectStereo()
        if !alvrInitialized {
            print("Initialize ALVR")
            alvrInitialized = true
            var refreshRates:[Float] = [100, 96, 90]
            
            // HACK: Detect hardware type
            if VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1) {
                refreshRates = [120, 100, 96, 90]
            }

            // The rates pointer must stay valid until alvr_initialize has copied it (a temporary array pointer does not)
            refreshRates.withUnsafeBufferPointer { rates in
                let capabilities = AlvrClientCapabilities(default_view_width: UInt32(renderWidth*2), default_view_height: UInt32(renderHeight*2), refresh_rates: rates.baseAddress, refresh_rates_count: UInt64(rates.count), foveated_encoding: true, encoder_high_profile: true, encoder_10_bits: true, encoder_av1: VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1), prefer_10bit: true, prefer_full_range: true, preferred_encoding_gamma: EventHandler.preferredEncodingGamma, prefer_hdr: false)
                alvr_initialize(/*capabilities=*/capabilities)
            }
            alvr_initialize_logging()
            alvr_set_decoder_input_callback(nil, { data in return EventHandler.shared.handleNals(frameData: data) })
            alvr_resume()
        }
    }
    
    // Starts the EventHandler thread.
    func start() {
        alvr_resume()

        fixAudioForDirectStereo()
        if !inputRunning {
            print("Starting event thread")
            inputRunning = true
            eventsThread = Thread {
                self.handleAlvrEvents()
            }
            eventsThread?.qualityOfService = .userInteractive
            eventsThread?.name = "Events Thread"
            eventsThread?.start()
            
            eventsWatchThread = Thread {
                self.eventsWatchdog()
            }
            eventsWatchThread?.qualityOfService = .background
            eventsWatchThread?.name = "Events Watchdog Thread"
            eventsWatchThread?.start()
            
            //outgoingWorker.restartWorkers()
        }
    }
    
    // Stops the EventHandler thread stream.
    func stop() {
        print("EventHandler.Stop")
        streamingActive = false
        // The decoder, the frame queue and the last shown frame are read by client_core's video thread (handleNals) and
        // the render thread while this runs (stream stop / restart): clear them under the lock those threads take.
        objc_sync_enter(frameQueueLock)
        vtDecompressionSession = nil
        videoFormat = nil
        decoderConfigBytes = nil
        consecutiveDecodeErrors = 0
        decoderRebuildPending = false
        frameQueue.removeAll()
        lastQueuedFrame = nil
        lastSubmittedTimestamp = 0
        objc_sync_exit(frameQueueLock)
        lastRequestedTimestamp = 0
        framesRendered = 0
        framesSinceLastIDR = 0
        framesSinceLastDecode = 0
        lastIpd = -1

        //outgoingWorker.stopWorkers()
        
        updateConnectionState(.disconnected)
    }
    
    // Currently unused
    func handleHeadsetRemovedOrReentry() {
        print("EventHandler.handleHeadsetRemovedOrReentry")
        lastIpd = -1
        framesRendered = 0
        framesSinceLastIDR = 0
        framesSinceLastDecode = 0
        lastRequestedTimestamp = 0
        objc_sync_enter(frameQueueLock)
        lastSubmittedTimestamp = 0
        lastQueuedFrame = nil
        objc_sync_exit(frameQueueLock)
    }
    
    // Various hacks to be performed when the headset is removed or the app is exiting.
    func handleHeadsetRemoved() {
        preventAudioCracklingOnExit()
        // Hand the Steam Controller back to the system on the way out, for the
        // same reason the audio session is torn down here: leaving it out of
        // lizard mode while nobody is looking at the app means its trackpads
        // quietly drive the desktop instead.
        InputDebugSession.shared.suspend()
        SteamControllerManager.shared.stop(.streaming)
    }

    // Various hacks to be performed when the headset is donned and VR is entering.
    func handleHeadsetEntered() {
        fixAudioForDirectStereo()
        updateSilentKeepAlive()
        InputDebugSession.shared.resume()
        SteamControllerManager.shared.start(.streaming)
        Task {
            await WorldTracker.shared.initializeAr()
        }
    }
    
    /// The silent keep-alive runs while the switch is on (also when the switch is turned on in the Entry window). Main thread.
    func updateSilentKeepAlive() {
        if holdStreamWhenHeadsetOff { SilentAudioKeepAlive.shared.start() } else { SilentAudioKeepAlive.shared.stop() }
    }

    // To be called when rendering is starting
    func handleRenderStarted() {
        // Prevent event thread rebooting if we can
        timeLastAlvrEvent = CACurrentMediaTime()
        timeLastFrameGot = CACurrentMediaTime()
        timeLastFrameSent = CACurrentMediaTime()
        timeLastFrameDecoded = CACurrentMediaTime()
    }

    // Ensure that the audio session is direct stereo, so that SteamVR can handle
    // all the fancy effects as it pleases.
    // Also ensures that the microphone uses the right noise cancellation.
    func fixAudioForDirectStereo() {
        audioIsOff = false
        let audioSession = AVAudioSession.sharedInstance()
        do {
            try audioSession.setActive(true)
            try audioSession.setCategory(.playAndRecord, options: [.mixWithOthers, .allowBluetoothA2DP, .allowAirPlay])
            try audioSession.setMode(.voiceChat)
            try audioSession.setPreferredOutputNumberOfChannels(2)
            try audioSession.setIntendedSpatialExperience(.bypassed)
        } catch {
            print("Failed to set the audio session configuration?")
        }
    }
    
    // On visionOS 1, the app would have audio crackling on exiting, so
    // we avoid it by quickly shutting off the audio on exit.
    func preventAudioCracklingOnExit() {
        if audioIsOff {
            return
        }
        audioIsOff = true
        SilentAudioKeepAlive.shared.stop()
        let audioSession = AVAudioSession.sharedInstance()
        do {
            try audioSession.setActive(false)
        } catch {
            print("Failed to set the audio session configuration? \(error)")
        }
    }

    // Handle mDNS broadcasts, should be called periodically (1-5s)
    func handleMdnsBroadcasts() {
        // HACK: Some mDNS clients seem to only see edge updates (ie, when a client appears/disappears)
        // so we just create/destroy this every 2s until we're streaming.
        timeLastSentMdnsBroadcast = CACurrentMediaTime()
        if mdnsListener != nil {
            mdnsListener!.cancel()
            mdnsListener = nil
            mdnsListenerRegistered = false
        }

        if mdnsListener == nil && !streamingActive {
            do {
                mdnsListener = try NWListener(using: .tcp)
            } catch {
                mdnsListener = nil
                print("Failed to create mDNS NWListener?")
            }
            
            if let listener = mdnsListener {
                let txtRecord = NWTXTRecord(["protocol" : getMdnsProtocolId(), "device_id" : getHostname(), "salt" : CACurrentMediaTime().description])
                listener.service = NWListener.Service(name: "ALVR Apple Vision Pro", type: getMdnsService(), txtRecord: txtRecord)

                // Handle errors if any
                listener.stateUpdateHandler = { newState in
                    switch newState {
                    case .ready:
                        print("mDNS listener is ready")
                    case .waiting(let error):
                        print("mDNS listener is waiting with error: \(error)")
                    case .failed(let error):
                        print("mDNS listener failed with error: \(error)")
                    default:
                        break
                    }
                    self.timeLastSentMdnsBroadcast = CACurrentMediaTime()
                }
                listener.serviceRegistrationUpdateHandler = { change in
                    print("mDNS registration updated:", change)
                    self.timeLastSentMdnsBroadcast = CACurrentMediaTime()
                    self.mdnsListenerRegistered = true
                }
                listener.newConnectionHandler = { connection in
                    connection.cancel()
                }

                listener.start(queue: DispatchQueue.global(qos: .background))
            }
        }
    }

    // Data which only needs to be sent periodically, such as battery percentage
    func handlePeriodicUpdatedValues() {
        if !UIDevice.current.isBatteryMonitoringEnabled {
            UIDevice.current.isBatteryMonitoringEnabled = true
        }
        let batteryLevel = UIDevice.current.batteryLevel
        let isCharging = UIDevice.current.batteryState == .charging
        if streamingActive {
            alvr_send_battery(WorldTracker.deviceIdHead, batteryLevel, isCharging)
            alvr_send_battery(WorldTracker.deviceIdLeftHand, WorldTracker.shared.leftControllerBatteryPercent, WorldTracker.shared.leftControllerBatteryIsCharging)
            alvr_send_battery(WorldTracker.deviceIdRightHand, WorldTracker.shared.rightControllerBatteryPercent, WorldTracker.shared.rightControllerBatteryIsCharging)
        }
        
        timeLastSentPeriodicUpdatedValues = CACurrentMediaTime()
    }
    
    // Make sure the event thread is always running, sometimes it gets lost.
    func eventsWatchdog() {
        while true {
            if eventHeartbeat == lastEventHeartbeat {
                if (renderStarted && numberOfEventThreadRestarts > 3) || numberOfEventThreadRestarts > 10 {
                    print("Event thread is MIA, exiting")
                    exit(0)
                }
                else {
                    print("Event thread is MIA, restarting event thread")
                    /*eventsThread = Thread {
                        self.handleAlvrEvents()
                    }
                    eventsThread?.name = "Events Thread"
                    eventsThread?.start()
                    numberOfEventThreadRestarts += 1*/
                }
            }
            
            DispatchQueue.main.async {
                self.exitIfBackgrounded()
            }

            lastEventHeartbeat = eventHeartbeat
            for _ in 0...5 {
                usleep(1000*1000)
            }
        }
    }
    
    func resetEncoding() {
        needsEncoderReset = true
    }

    /// What the render thread shows at this vsync (Renderer.renderFrame).
    enum DisplayPick {
        case none
        /// a decoded frame taken from the queue
        case fresh(QueuedFrame)
        /// the last frame again, because visionOS skipped our last submission of it (not a repeat for the wearer)
        case resubmit(QueuedFrame)
        /// no new frame in time: the last one again, reprojected
        case reprojected(QueuedFrame)
    }

    /// Render thread: waits up to `timeout` for a decoded frame. Everything it reads (queue, last shown frame, last
    /// submitted timestamp) is written by other threads (decoder output, command-buffer completion, stream stop), so
    /// every read happens under frameQueueLock and the last shown frame is read once.
    func pollFrameForDisplay(timeout: Double, presentationNs: UInt64 = 0) -> DisplayPick {
        let startPollTime = CACurrentMediaTime()
        while true {
            sched_yield()
            objc_sync_enter(frameQueueLock)
            // If visionOS skipped our last frame, let the queue fill up a bit
            if let last = lastQueuedFrame, last.timestamp != lastSubmittedTimestamp && frameQueue.count < 2 {
                objc_sync_exit(frameQueueLock)
                tickResubmit += 1
                return .resubmit(last)
            }
            if !frameQueue.isEmpty {
                if EventHandler.catchUpPick && frameQueue.count >= 2 {
                    catchUpDrops += frameQueue.count - 1
                    frameQueue.removeFirst(frameQueue.count - 1)
                }
                if presentationNs > 0 && frameQueue.count >= 2, let L = targetLowDist() {
                    // the newest frame that is not early; everything older than it has had its tick
                    var chosen = -1
                    for i in stride(from: frameQueue.count - 1, through: 0, by: -1) {
                        let ts = frameQueue[i].timestamp
                        if ts < presentationNs && presentationNs - ts >= L - L / 20 { chosen = i; break }   // 5 % tolerance on the period grid
                    }
                    if chosen > 0 {
                        catchUpDrops += chosen
                        frameQueue.removeFirst(chosen)
                    }
                }
                let f = frameQueue.removeFirst()
                if presentationNs > f.timestamp {
                    targetDist[targetDistN % targetDist.count] = presentationNs - f.timestamp
                    targetDistN += 1
                }
                objc_sync_exit(frameQueueLock)
                tickFresh += 1
                return .fresh(f)
            }
            let last = lastQueuedFrame
            objc_sync_exit(frameQueueLock)
            if CACurrentMediaTime() - startPollTime > timeout {
                // Recycle old frame with old timestamp/anchor (visionOS doesn't do timewarp for us?)
                if last != nil { tickReprojected += 1 } else { tickNone += 1 }
                return last.map { .reprojected($0) } ?? .none
            }
        }
    }

    /// Render thread: the frame this vsync showed (nil: none), the reference for the next pick.
    func publishShownFrame(_ frame: QueuedFrame?) {
        objc_sync_enter(frameQueueLock)
        lastQueuedFrame = frame
        objc_sync_exit(frameQueueLock)
    }

    /// Command-buffer completion: true the first time a frame's timestamp is submitted (report it to the streamer then).
    func markSubmitted(_ timestamp: UInt64) -> Bool {
        objc_sync_enter(frameQueueLock)
        defer { objc_sync_exit(frameQueueLock) }
        if lastSubmittedTimestamp == timestamp { return false }
        lastSubmittedTimestamp = timestamp
        return true
    }

    /// client_core's video thread: a frame went into the decoder and no picture came out. A broken reference chain heals at
    /// the next IDR (VideoHandler asks for one); a session that stays dead for a second of frames (invalidated after a
    /// pause, or built from parameter sets that no longer match the stream) is rebuilt from the last decoder config.
    func noteDecodeFailure(session: VTDecompressionSession) {
        objc_sync_enter(frameQueueLock)
        consecutiveDecodeErrors += 1
        let failures = consecutiveDecodeErrors
        let stillCurrent = vtDecompressionSession === session
        let config = decoderConfigBytes
        objc_sync_exit(frameQueueLock)
        guard failures >= Int(refreshRate), stillCurrent, config != nil, currentCodec != ALVR_CODEC_AV1.rawValue else { return }
        // Not from here: this runs inside the old session's output handler. The next handleNals rebuilds it, outside any decode.
        objc_sync_enter(frameQueueLock)
        decoderRebuildPending = true
        objc_sync_exit(frameQueueLock)
    }

    /// Builds a decoder session from parameter sets and publishes it (session and format together) under the frame-queue lock.
    func installDecoder(config: [UInt8], codec: Int) {
        var bytes = config.isEmpty ? [UInt8(0)] : config
        let (session, format) = bytes.withUnsafeMutableBufferPointer { VideoHandler.createVideoDecoder(initialNals: $0, codec: codec) }
        objc_sync_enter(frameQueueLock)
        vtDecompressionSession = session
        videoFormat = format
        decoderConfigBytes = session != nil ? config : nil
        consecutiveDecodeErrors = 0
        decoderRebuildPending = false
        objc_sync_exit(frameQueueLock)
        if session == nil {
            streamLog("decoder session could not be created from \(config.count) config bytes (codec \(codec))")
        }
    }

    /// A stream transition worth seeing in the streamer's log (`[stream]` lines; client errors reach the host log, prints
    /// do not). Only for rare events: never per frame.
    func streamLog(_ line: String) {
        print(line)
        ("[stream] " + line).withCString { alvr_log(UInt8(ALVR_LOG_LEVEL_ERROR.rawValue), $0) }
    }

    /// Any thread. True when the app is in the background right now (visionOS: headset off, or the app out of sight).
    func appIsInBackground() -> Bool {
        if Thread.isMainThread { return UIApplication.shared.applicationState == .background }
        return DispatchQueue.main.sync { UIApplication.shared.applicationState == .background }
    }

    /// Render thread, the layer was invalidated and no link was lost: waits up to 1.5 s for the background state, which can
    /// arrive after the layer's end. True = the headset is off (keep the stream), false = the wearer left (the old path).
    func layerEndedWithHeadsetOff() -> Bool {
        guard streamingActive && holdStreamWhenHeadsetOff else { return false }
        for _ in 0..<15 {
            if appIsInBackground() { return true }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return false
    }

    /// Main thread. With a stream up, the app stays alive in the background (headset off) for `backgroundHoldMax`: the audio
    /// session keeps it running and the connection open, and the picture is not decoded (handleNals drops it). A link that ends
    /// during that time does not end the hold (the app quit then before: the PC ends the connection two seconds after the
    /// headset stops answering, so every longer sleep closed the app): the app stays, client_core keeps listening, and the wearer
    /// comes back into the game when the stream is up again. Without a stream when it goes to the background the app leaves, once
    /// the state has held for a second: a one-off background report during a stream transition must not close the app.
    func exitIfBackgrounded() {
        let state = UIApplication.shared.applicationState
        let now = CACurrentMediaTime()
        if state != .background {
            if endHold(now) {
                let streaming = streamingActive
                if streaming {
                    streamLog(String(format: "back from the background after %.1f s: stream resumed, keyframe requested", now - backgroundHoldStart))
                } else {
                    streamLog(String(format: "back from the background after %.1f s: the stream ended while the headset was off, waiting for the streamer", now - backgroundHoldStart))
                }
                handleHeadsetRemovedOrReentry()
                resetEncoding()
                timeLastFrameGot = now
                timeLastFrameSent = now
                // 1.4 (headset test 2026-11-19: frames arrived after the hold, none decoded for 30 s): visionOS can invalidate the
                // decoder session while the app is in the background, so the next frame builds a new one from the saved parameter sets
                objc_sync_enter(frameQueueLock)
                if decoderConfigBytes != nil && currentCodec != ALVR_CODEC_AV1.rawValue { decoderRebuildPending = true }
                objc_sync_exit(frameQueueLock)
                if streaming {
                    setReturnPending(false)
                    reenterAfterHold()
                } else {
                    // nothing to show yet: the re-entry runs when the stream starts (handleAlvrEvents). A stream that started between
                    // the read above and here is taken now.
                    setReturnPending(true)
                    if streamingActive && takeReturnPending() { reenterAfterHold() }
                    // The core must be listening for the streamer to be found again. It is not when the layer ended through the
                    // render loop's ordinary branch during the hold (the background state came later than the 1.5 s it waits for:
                    // alvr_pause). alvr_resume only sets the core's state; not on the main thread: it waits for a pause in progress.
                    DispatchQueue.global(qos: .userInitiated).async { alvr_resume() }
                }
            }
            if backgroundSince != 0 {
                streamLog(String(format: "app was in the background for %.2f s, back now: not exiting", now - backgroundSince))
            }
            backgroundSince = 0
            backgroundWithStream = false
            return
        }
        if backgroundSince == 0 {
            backgroundSince = now
            backgroundWithStream = streamingActive
            return
        }
        if streamingActive { backgroundWithStream = true }
        if now - backgroundSince < 1.0 {
            return
        }
        if backgroundWithStream && alvrInitialized && holdStreamWhenHeadsetOff && now - backgroundSince < EventHandler.backgroundHoldMax {
            if beginHold() {
                backgroundHoldStart = backgroundSince
                if streamingActive {
                    streamLog("app in the background with a stream up: holding the connection (audio only) for up to \(Int(EventHandler.backgroundHoldMax)) s")
                } else {
                    streamLog("app in the background, the stream ended before the hold began: staying for the wearer's return for up to \(Int(EventHandler.backgroundHoldMax)) s")
                }
            }
            return
        }
        streamLog(heldInBackground ? "background hold over: exiting" : "App in background, exiting")
        preventAudioCracklingOnExit()
        if let service = self.mdnsListener {
            service.cancel()
            self.mdnsListener = nil
        }
        // Stops the lizard-mode keepalive. This works precisely
        // because it is the *absence* of traffic and not a
        // write: nothing has to reach the controller before
        // exit(0) kills us, and the controller's own watchdog
        // restores lizard mode a few seconds later.
        SteamControllerManager.shared.stopAll()
        exit(0)
    }

    /// Main thread, the headset is back after a hold and a stream is up: back into the game. The layer ended during the hold: the
    /// space is opened again. The layer was only paused: nothing to do unless the render loop does not run again (headset test
    /// 2026-11-19: no tracking came after the resume); if the space has not rendered a frame 2 s later, it is opened again.
    private func reenterAfterHold() {
        if takeResumeAfterHold() {
            if let resume = onResumeStream { resume() }
            return
        }
        let backAt = CACurrentMediaTime()
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [self] in
            guard streamingActive, !heldInBackground, framesRendered == 0, let resume = onResumeStream else { return }
            streamLog(String(format: "the immersive space did not render again %.1f s after the headset came back: opening it again", CACurrentMediaTime() - backAt))
            reenterRequested = true
            resume()
        }
    }
    
    // Poll for NALs and and, when decoded, add them to the frameQueue
    func handleNals(frameData: AlvrVideoFrameData) -> Bool {
        var retVal = true
        self.timeLastFrameGot = CACurrentMediaTime()
        // Frames resuming after a pause of the streamer (a stalled or loading game sends nothing) restart the no-decode clock:
        // the 30 s reconnect rule is about frames that arrive and do not decode, not about the silence before them.
        if self.timeLastFrameGot - self.timeLastNalArrived > 1.0 {
            self.timeLastFrameSent = self.timeLastFrameGot
        }
        self.timeLastNalArrived = self.timeLastFrameGot
        
        // Prevent NAL buildup
        if !self.renderStarted || self.heldInBackground {
            //VideoHandler.abandonAllPendingNals()
            retVal = true
            return retVal
        }
        
        if self.needsEncoderReset {
            self.needsEncoderReset = false
            print("Resetting encoder")
            retVal = false
            return retVal
        }
        
        let timestamp = frameData.timestamp_ns
        let nal = UnsafeMutableBufferPointer<UInt8>(start: UnsafeMutablePointer(mutating: frameData.buffer_ptr), count: Int(frameData.buffer_size))
        
        objc_sync_enter(self.frameQueueLock)
        self.framesSinceLastIDR += 1

        // If we're receiving NALs timestamped from >400ms ago, stop decoding them
        // to prevent a cascade of needless decoding lag
        let ns_diff_from_last_req_ts = self.lastRequestedTimestamp > timestamp ? self.lastRequestedTimestamp &- timestamp : 0
        let lagSpiked = (ns_diff_from_last_req_ts > 1000*1000*600 && self.framesSinceLastIDR > Int(refreshRate*2))
        
        if CACurrentMediaTime() - self.stutterSampleStart >= 60.0 {
            print("Stuttter events in the last minute:", self.stutterEventsCounted)
            self.stutterSampleStart = CACurrentMediaTime()
            
            if self.stutterEventsCounted >= 50 {
                print("stutter detected!")
            }
            
            self.stutterEventsCounted = 0
        }
        if ns_diff_from_last_req_ts > 1000*1000*40 {
            if (CACurrentMediaTime() - self.lastStutterTime > 0.25 && CACurrentMediaTime() - self.lastStutterTime < 10.0) || ns_diff_from_last_req_ts > 1000*1000*100 {
                self.stutterEventsCounted += 1
                //print(ns_diff_from_last_req_ts, CACurrentMediaTime() - lastStutterTime)
            }
            self.lastStutterTime = CACurrentMediaTime()
        }
        // TODO: adjustable framerate
        // TODO: maybe also call this if we fail to decode for too long.
        if self.lastRequestedTimestamp != 0 && (lagSpiked || self.framesSinceLastDecode > Int(refreshRate*2)) {
            objc_sync_exit(self.frameQueueLock)

            print("Handle spike! lagSpiked=\(lagSpiked) lastRequestedTimestamp=\(self.lastRequestedTimestamp), timestamp=\(timestamp), framesSinceLastDecode=\(self.framesSinceLastDecode) framesSinceLastIDR=\(self.framesSinceLastIDR) ns_diff_from_last_req_ts=\(ns_diff_from_last_req_ts)")

            // We have to request an IDR to resume the video feed
            
            self.framesSinceLastIDR = 0
            self.framesSinceLastDecode = 0

            retVal = false
            return retVal
        }
        objc_sync_exit(self.frameQueueLock)
        
        self.framesSinceLastDecode = 0
        
        let startedDecodeTime = CACurrentMediaTime()
        
        if currentCodec == ALVR_CODEC_AV1.rawValue && !av1InstantiatedForReal {
            print("Creating AV1 codec for real now.")
            let (attemptVtDecompressionSession, attemptVideoFormat) = VideoHandler.createVideoDecoder(initialNals: nal, codec: currentCodec)
            if attemptVtDecompressionSession != nil && attemptVideoFormat != nil {
                objc_sync_enter(frameQueueLock)
                vtDecompressionSession = attemptVtDecompressionSession
                videoFormat = attemptVideoFormat
                objc_sync_exit(frameQueueLock)
                av1InstantiatedForReal = true
            }
        }

        // A session that stopped producing pictures (noteDecodeFailure) is rebuilt here, between two decodes
        objc_sync_enter(frameQueueLock)
        let rebuildConfig = decoderRebuildPending ? decoderConfigBytes : nil
        decoderRebuildPending = false
        objc_sync_exit(frameQueueLock)
        if let rebuildConfig {
            streamLog("decoder produced no picture for a second of frames: rebuilding the decoder session")
            installDecoder(config: rebuildConfig, codec: currentCodec)
            resetEncoding()
        }

        // Session and format are swapped by the events thread (decoder config, stream stop): take both under the lock, once.
        objc_sync_enter(frameQueueLock)
        let sessionNow = self.vtDecompressionSession
        let formatNow = self.videoFormat
        objc_sync_exit(frameQueueLock)

        if let vtDecompressionSession = sessionNow, let videoFormatNow = formatNow {
            VideoHandler.feedVideoIntoDecoder(decompressionSession: vtDecompressionSession, nals: nal, timestamp: timestamp, videoFormat: videoFormatNow, codec: currentCodec) { [self] imageBuffer in
                guard let imageBuffer = imageBuffer else {
                    //print("Frame not decoded")
                    noteDecodeFailure(session: vtDecompressionSession)
                    return
                }
                objc_sync_enter(frameQueueLock)
                consecutiveDecodeErrors = 0
                objc_sync_exit(frameQueueLock)
                //print("Frame decoded")
                
                if (CACurrentMediaTime() - startedDecodeTime > Double(50*MSEC_PER_SEC)) {
                    objc_sync_enter(frameQueueLock)

                    print("Handle decode overrun!", CACurrentMediaTime() - startedDecodeTime, framesSinceLastDecode, framesSinceLastIDR, ns_diff_from_last_req_ts)

                    // We have to request an IDR to resume the video feed
                    resetEncoding()
                    
                    framesSinceLastIDR = 0
                    framesSinceLastDecode = 0
                    objc_sync_exit(frameQueueLock)

                    return
                }
                
                timeLastFrameDecoded = CACurrentMediaTime()

                // Outside frameQueueLock: the call takes client_core's statistics mutex, and the render thread's frame pick
                // takes frameQueueLock. Reported before the frame is queued, so its compositor start cannot come first.
                alvr_report_frame_decoded(timestamp)

                objc_sync_enter(frameQueueLock)
                framesSinceLastDecode = 0
                if frameQueueLastTimestamp != timestamp || true
                {
                    let dummyPose = AlvrPose()
                    let viewParamsDummy = [AlvrViewParams(pose: dummyPose, fov: viewFovs[0]), AlvrViewParams(pose: dummyPose, fov: viewFovs[1])]

                    // TODO: For some reason, really low frame rates seem to decode the wrong image for a split second?
                    // But for whatever reason this is fine at high FPS.
                    // From what I've read online, the only way to know if an H264 frame has actually completed is if
                    // the next frame is starting, so keep this around for now just in case.
                    if frameQueueLastImageBuffer != nil {
                        //frameQueue.append(QueuedFrame(imageBuffer: frameQueueLastImageBuffer!, timestamp: frameQueueLastTimestamp))
                        frameQueue.append(QueuedFrame(imageBuffer: imageBuffer, timestamp: timestamp, viewParamsValid: false, viewParams: viewParamsDummy))
                    }
                    else {
                        frameQueue.append(QueuedFrame(imageBuffer: imageBuffer, timestamp: timestamp, viewParamsValid: false, viewParams: viewParamsDummy))
                    }
                    // TODO: make this configurable
                    if frameQueue.count > 2 {
                        queueOverflowDrops += 1
                        frameQueue.removeFirst()
                    }


                    frameQueueLastTimestamp = timestamp
                    frameQueueLastImageBuffer = imageBuffer
                    timeLastFrameSent = CACurrentMediaTime()
                }

                // Pull the very last imageBuffer for a given timestamp
                if frameQueueLastTimestamp == timestamp {
                    frameQueueLastImageBuffer = imageBuffer
                }

                objc_sync_exit(frameQueueLock)
                //print("End VT callback")
            }
        } else {
            let nalViewsPtrDiscarded = UnsafeMutablePointer<AlvrViewParams>.allocate(capacity: 2)
            defer { nalViewsPtrDiscarded.deallocate() }

            alvr_report_frame_decoded(timestamp)
            alvr_report_compositor_start(timestamp, nalViewsPtrDiscarded)
            alvr_report_submit(timestamp, 0)
            
            print("Force reset decoder")
            
            //return false
            retVal = false
            return retVal
        }
        
        //print("Return from callback")
        
        if self.needsEncoderReset {
            self.needsEncoderReset = false
            //print("Resetting encoder (post)")
            return false
        }
        
        return retVal
    }
    
    func getHostVersion() -> String {
        var byteArray = [UInt8](repeating: 0, count: 256)

        byteArray.withUnsafeMutableBytes { (ptr: UnsafeMutableRawBufferPointer) -> Void in
            let cStringPtr = ptr.bindMemory(to: CChar.self).baseAddress
            
            alvr_get_server_version(cStringPtr)
        }
        
        if let utf8String = String(bytes: byteArray, encoding: .utf8) {
            let ret = utf8String.trimmingCharacters(in: ["\0"]);
            return ret;
        } else {
            print("Unable to decode alvr_get_server_version into a UTF-8 string.")
            return "failed to decode host version";
        }
    }
    
    // Returns the ALVR hostname in the format "NNNN.client.alvr"
    func getHostname() -> String {
        var byteArray = [UInt8](repeating: 0, count: 256)

        byteArray.withUnsafeMutableBytes { (ptr: UnsafeMutableRawBufferPointer) -> Void in
            let cStringPtr = ptr.bindMemory(to: CChar.self).baseAddress
            
            alvr_hostname(cStringPtr)
        }
        
        if let utf8String = String(bytes: byteArray, encoding: .utf8) {
            let ret = utf8String.trimmingCharacters(in: ["\0"]);
            return ret + ".alvr"; // Hack: runtime needs to fix this D:
        } else {
            print("Unable to decode alvr_hostname into a UTF-8 string.")
            return "unknown.client.alvr";
        }
    }
    
    // Gets the mDNS service name from the client framework, usually "_alvr._tcp"
    func getMdnsService() -> String {
        var byteArray = [UInt8](repeating: 0, count: 256)

        byteArray.withUnsafeMutableBytes { (ptr: UnsafeMutableRawBufferPointer) -> Void in
            let cStringPtr = ptr.bindMemory(to: CChar.self).baseAddress
            
            alvr_mdns_service(cStringPtr)
        }
        
        if let utf8String = String(bytes: byteArray, encoding: .utf8) {
            let ret = utf8String.trimmingCharacters(in: ["\0"]);
            return ret.replacing(".local", with: "", maxReplacements: 1);
        } else {
            print("Unable to decode alvr_mdns_service into a UTF-8 string.")
            return "_alvr._tcp";
        }
    }
    
    // Gets the mDNS protocol ID, used to identify the client version to the Streamer
    // and ensure the protocol versions match.
    func getMdnsProtocolId() -> String {
        var byteArray = [UInt8](repeating: 0, count: 256)

        byteArray.withUnsafeMutableBytes { (ptr: UnsafeMutableRawBufferPointer) -> Void in
            let cStringPtr = ptr.bindMemory(to: CChar.self).baseAddress
            
            alvr_protocol_id(cStringPtr)
        }
        
        if let utf8String = String(bytes: byteArray, encoding: .utf8) {
            let ret = utf8String.trimmingCharacters(in: ["\0"]);
            return ret;
        } else {
            print("Unable to decode alvr_protocol_id into a UTF-8 string.")
            return "unknown";
        }
    }
    
    // Restart the ALVR client framework's event thread if it's unresponsive.
    func kickAlvr() {
        stop()
        alvrInitialized = false
        alvr_destroy()
        initializeAlvr()
        
        timeLastAlvrEvent = CACurrentMediaTime()
        timeLastFrameGot = CACurrentMediaTime()
        timeLastFrameSent = CACurrentMediaTime()
        
        clearHostVersion()
    }

    // The main event thread
    func handleAlvrEvents() {
        print("Start event thread...")
        Thread.setThreadPriority(0.9)
        currentCodec = -1
        av1InstantiatedForReal = false
        while inputRunning {
            eventHeartbeat += 1
            // Send periodic updated values, such as battery percentage, once every five seconds
            let currentTime = CACurrentMediaTime()
            if currentTime - timeLastSentPeriodicUpdatedValues >= 15.0 {
                handlePeriodicUpdatedValues()
            }
            if (currentTime - timeLastSentMdnsBroadcast >= 2.1 && self.mdnsListenerRegistered) || (currentTime - timeLastSentMdnsBroadcast >= 5.1) {
                handleMdnsBroadcasts()
            }
            
            if currentTime - timeLastCheckedBackgrounded >= 0.1 {
                timeLastCheckedBackgrounded = CACurrentMediaTime()
                DispatchQueue.main.async {
                    self.exitIfBackgrounded()
                }
                
                if (!renderStarted || heldInBackground) && streamingActive {
                    WorldTracker.shared.sendFakeTracking(viewFovs: viewFovs, targetTimestamp: CACurrentMediaTime() - 1.0)
                }

                // A dead link must not leave the wearer in a frozen scene (nor end the app): after a grace period go back to the
                // Entry window. client_core keeps listening, so the streamer is found again by itself and auto-connect re-enters.
                if renderStarted, !leaveRequested, let lost = streamLostSince, !streamingActive,
                   CACurrentMediaTime() - lost >= EventHandler.leaveStreamAfter {
                    leaveRequested = true
                    streamLostSince = nil
                    streamLog(String(format: "link lost for %.0f s: leaving the immersive space (the core keeps listening for the streamer)", CACurrentMediaTime() - lost))
                    if let leave = onLeaveStream { DispatchQueue.main.async { leave() } }
                }
            }
            
            let diffSinceLastEvent = 0.0//currentTime - timeLastAlvrEvent
            let diffSinceLastNal = currentTime - timeLastFrameGot
            let diffSinceLastDecode = currentTime - timeLastFrameSent
            /*if (!renderStarted && timeLastAlvrEvent != 0 && timeLastFrameGot != 0 && (diffSinceLastEvent >= 20.0 || diffSinceLastNal >= 20.0))
               || (renderStarted && timeLastAlvrEvent != 0 && timeLastFrameGot != 0 && (diffSinceLastEvent >= 30.0 || diffSinceLastNal >= 30.0))
               || (renderStarted && timeLastFrameSent != 0 && (diffSinceLastDecode >= 30.0)) {
                EventHandler.shared.updateConnectionState(.disconnected)
                
                print("Kick ALVR...")
                print("diffSinceLastEvent:", diffSinceLastEvent)
                print("diffSinceLastNal:", diffSinceLastNal)
                print("diffSinceLastDecode:", diffSinceLastDecode)
                kickAlvr()
            }*/
            
            // Silence from the streamer is not a fault: it sends nothing while a game stalls or loads, and a dead link is
            // already caught by client_core's keepalive (2 s). Tearing the connection down is only for a decoder that
            // receives frames and has shown none for 30 s.
            // Not while the app is held with the headset off (no picture is decoded then, on purpose), and for 30 s after the return
            // at the earliest: the hold flag and the start of that window are read together (decodeWatchState).
            let watch = decodeWatchState()
            if renderStarted && !watch.held && timeLastFrameSent != 0 && diffSinceLastDecode >= 30.0 && currentTime - watch.eligibleSince >= 30.0
                && currentTime - timeLastNalArrived < 1.0 {
                EventHandler.shared.updateConnectionState(.disconnected)
                
                streamLog(String(format: "Kick ALVR: frames arrive but none decoded for %.0f s, reconnecting", diffSinceLastDecode))

                alvr_report_fatal_decoder_error("Gimme frames >:(")
                
                timeLastAlvrEvent = CACurrentMediaTime()
                timeLastFrameGot = CACurrentMediaTime()
                timeLastFrameSent = CACurrentMediaTime()
            }
            
            // (not while held with the headset off: the resume asks for the keyframe)
            if alvrInitialized && !heldInBackground && (diffSinceLastNal >= 5.0) {
                print("Request IDR")
                resetEncoding()
                timeLastFrameGot = CACurrentMediaTime()
            }

            var alvrEvent = AlvrEvent()
            let res = alvr_poll_event(&alvrEvent)
            if !res {
                Thread.sleep(forTimeInterval: 0.001)
                continue
            }
            timeLastAlvrEvent = CACurrentMediaTime()
            switch UInt32(alvrEvent.tag) {
            case ALVR_EVENT_HUD_MESSAGE_UPDATED.rawValue:
                print("hud message updated")
                if !renderStarted {
                    let hudMessageBuffer = UnsafeMutableBufferPointer<CChar>.allocate(capacity: 1024)
                    alvr_hud_message(hudMessageBuffer.baseAddress)
                    let message = String(cString: hudMessageBuffer.baseAddress!, encoding: .utf8)!
                    if message.starts(with: "The streamer is restarting") {
                        if streamingActive {
                            streamingActive = false
                            stop()
                            timeLastAlvrEvent = CACurrentMediaTime()
                            timeLastFrameSent = CACurrentMediaTime()
                            currentCodec = -1
                        }
                    }
                    parseMessage(message)
                    print(message)
                    hudMessageBuffer.deallocate()
                }
                Settings.clearSettingsCache()
                updateHostVersion()
            case ALVR_EVENT_STREAMING_STARTED.rawValue:
                print("streaming started \(alvrEvent.STREAMING_STARTED)")
                updateHostVersion()
                numberOfEventThreadRestarts = 0
                setHeadsetView(nil)   // the box is per connection: the streamer sends it again after this event
                
                encodingGamma = alvrEvent.STREAMING_STARTED.encoding_gamma
                negotiatedRefreshRate = alvrEvent.STREAMING_STARTED.refresh_rate_hint
                enableHdr = alvrEvent.STREAMING_STARTED.enable_hdr
                streamLostSince = nil
                if !streamingActive {
                    streamEvent = alvrEvent
                    streamingActive = true
                    resetEncoding()
                    framesSinceLastIDR = 0
                    framesSinceLastDecode = 0
                    lastIpd = -1
                    currentCodec = -1
                    EventHandler.shared.updateConnectionState(.connected)
                }
                // the wearer came back from a hold while the link was down: the stream is here now, back into the game
                if takeReturnPending() {
                    streamLog("the streamer is back after a hold that outlived the link: resuming")
                    DispatchQueue.main.async { self.reenterAfterHold() }
                }
                if !renderStarted {
                    WorldTracker.shared.sendFakeTracking(viewFovs: viewFovs, targetTimestamp: CACurrentMediaTime() - 1.0)
                }
                Settings.clearSettingsCache()
            case ALVR_EVENT_STREAMING_STOPPED.rawValue:
                print("streaming stopped")
                if heldInBackground {
                    print("the stream ended while the app is held in the background: staying for the wearer's return (the core keeps listening)")
                }
                setHeadsetView(nil)
                if renderStarted && streamLostSince == nil { streamLostSince = CACurrentMediaTime() }
                if streamingActive {
                    streamingActive = false
                    stop()
                    timeLastAlvrEvent = CACurrentMediaTime()
                    timeLastFrameSent = CACurrentMediaTime()
                    currentCodec = -1
                }
                Settings.clearSettingsCache()
                clearHostVersion()
            case ALVR_EVENT_HAPTICS.rawValue:
                //print("haptics: \(alvrEvent.HAPTICS)")
                let haptics = alvrEvent.HAPTICS
                var duration = Double(haptics.duration_s)
                
                // Hack: Controllers can't do 10ms vibrations.
                if duration < 0.032 {
                    duration = 0.032
                }
                if haptics.device_id == WorldTracker.deviceIdLeftHand {
                    WorldTracker.shared.leftHapticsStart = CACurrentMediaTime()
                    WorldTracker.shared.leftHapticsEnd = CACurrentMediaTime() + duration
                    WorldTracker.shared.leftHapticsFreq = haptics.frequency
                    WorldTracker.shared.leftHapticsAmplitude = haptics.amplitude
                }
                else {
                    WorldTracker.shared.rightHapticsStart = CACurrentMediaTime()
                    WorldTracker.shared.rightHapticsEnd = CACurrentMediaTime() + duration
                    WorldTracker.shared.rightHapticsFreq = haptics.frequency
                    WorldTracker.shared.rightHapticsAmplitude = haptics.amplitude
                }
            case ALVR_EVENT_DECODER_CONFIG.rawValue:
                streamingActive = true
                currentCodec = Int(alvrEvent.DECODER_CONFIG.codec)
                print("create decoder \(alvrEvent.DECODER_CONFIG) codec ID: \(currentCodec)")
                Settings.clearSettingsCache()
                updateHostVersion()

                // The streamer re-sends the same config with every IDR: keep the session then. New parameter sets (the
                // encoder was rebuilt with another size or format on the same connection) need a new session: the old one
                // cannot decode the new stream.
                let numBytes = Int(alvr_get_decoder_config(nil))
                var config = [UInt8](repeating: 0, count: max(numBytes, 0))
                if numBytes > 0 {
                    config.withUnsafeMutableBufferPointer { p in
                        p.baseAddress!.withMemoryRebound(to: CChar.self, capacity: numBytes) { _ = alvr_get_decoder_config($0) }
                    }
                }
                objc_sync_enter(frameQueueLock)
                let haveSession = vtDecompressionSession != nil
                let sameConfig = decoderConfigBytes == config
                objc_sync_exit(frameQueueLock)
                if !haveSession || !sameConfig {
                    if haveSession {
                        streamLog("decoder config changed (\(config.count) bytes): new decoder session")
                    }
                    av1InstantiatedForReal = false
                    installDecoder(config: config, codec: currentCodec)
                    if haveSession {
                        resetEncoding()
                    }
                }

                EventHandler.shared.updateConnectionState(.connected)
                //WorldTracker.shared.needsRecenterTrigger = true
             case ALVR_EVENT_REAL_TIME_CONFIG.rawValue:
                print("TODO real-time config")
            case ALVR_EVENT_RESERVED_MESSAGE.rawValue:
                let n = Int(alvr_reserved_message(nil))
                if n > 1 {
                    let buf = UnsafeMutablePointer<CChar>.allocate(capacity: n)
                    alvr_reserved_message(buf)
                    applyReservedMessage(String(cString: buf))
                    buf.deallocate()
                }
             default:
                 print("unknown msg")
             }
             Thread.sleep(forTimeInterval: 0.0001)
        }
        
        print("Events thread stopped")
    }
    
    func updateConnectionState(_ newState: ConnectionState) {
        if renderStarted || self.connectionState == newState {
            return
        }
        DispatchQueue.main.async {
            self.connectionState = newState
        }
    }

    func parseMessage(_ message: String) {
        var flavorText = ""
        let lines = message.components(separatedBy: "\n")
        for line in lines {
            if line == "" {
                continue
            }
            if line.starts(with: "ALVR") {
                let split = line.split(separator: " ")
                if split.count == 2 {
                    updateVersion(split[1].trimmingCharacters(in: .whitespaces))
                    continue
                }
            }
            let keyValuePair = line.split(separator: ":")
            if keyValuePair.count == 2 {
                let key = keyValuePair[0].trimmingCharacters(in: .whitespaces)
                let value = keyValuePair[1].trimmingCharacters(in: .whitespaces)
                
                if key == "hostname" {
                    updateHostname(getHostname())
                } else if key == "IP" {
                    updateIP(value)
                }
            }
            else {
                flavorText += line + "\n"
            }
        }
        
        if flavorText == "The stream will begin soon\nPlease wait...\n" {
            flavorText = "The stream is ready."
        }
        
        DispatchQueue.main.async {
            self.connectionFlavorText = flavorText
        }
    }

    func updateHostname(_ newHostname: String) {
        DispatchQueue.main.async {
            self.hostname = newHostname
        }
    }

    func updateIP(_ newIP: String) {
        DispatchQueue.main.async {
            self.IP = newIP
        }
    }

    func updateVersion(_ newVersion: String) {
        DispatchQueue.main.async {
            self.alvrVersion = newVersion
        }
    }
    
    func updateHostVersion() {
        DispatchQueue.main.async {
            self.hostAlvrVersion = self.getHostVersion()
            let majorMinorRev = self.hostAlvrVersion.split(separator: ".")
            if majorMinorRev.count >= 3 {
                self.hostAlvrMajor = Int(majorMinorRev[0]) ?? 20
                self.hostAlvrMinor = Int(majorMinorRev[1]) ?? 11
                self.hostAlvrRevision = Int(majorMinorRev[2]) ?? 0
                print("Host version: v\(self.hostAlvrMajor).\(self.hostAlvrMinor).\(self.hostAlvrRevision), raw: \(self.hostAlvrVersion)")
            }
        }
    }
    
    func clearHostVersion() {
        DispatchQueue.main.async {
            self.hostAlvrVersion = ""
        }
    }

    func isHostVersionAtLeast(_ major: Int, _ minor: Int, _ revision: Int) -> Bool {
        if hostAlvrMajor != major { return hostAlvrMajor > major }
        if hostAlvrMinor != minor { return hostAlvrMinor > minor }
        return hostAlvrRevision >= revision
    }
}

enum ConnectionState {
    case connected, disconnected, connecting
}

struct QueuedFrame {
    let imageBuffer: CVImageBuffer
    let timestamp: UInt64
    let viewParamsValid: Bool
    let viewParams: [AlvrViewParams]
}
