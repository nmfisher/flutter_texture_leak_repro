import Cocoa
import FlutterMacOS
import CoreVideo
import IOSurface
import Metal

class MainFlutterWindow: NSWindow {
  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)

    LeakTexturePlugin.register(
      with: flutterViewController.registrar(forPlugin: "LeakTexturePlugin"))

    super.awakeFromNib()
  }
}

// ---------------------------------------------------------------------------
// Standalone repro for the macOS external-texture leak. No thermion dependency.
//
// This plugin owns CVPixelBuffers and a FlutterTexture adapter and mirrors the
// exact ownership contract thermion uses: copyPixelBuffer returns
// Unmanaged.passRetained(pixelBuffer) — a +1 the caller (Flutter) is expected
// to release.
//
// Two modes:
//  - reuse (default, mirrors thermion): one persistent IOSurface-backed
//    CVPixelBuffer; copyPixelBuffer hands the same buffer (+1) each call.
//  - track: a FRESH CVPixelBuffer per copyPixelBuffer call, created with a
//    release callback so created vs released counts expose whether Flutter
//    actually releases every buffer it is handed.
// ---------------------------------------------------------------------------

private let leakLock = NSLock()
private var leakCreated: Int64 = 0
private var leakReleased: Int64 = 0

private func leakGetCounters() -> [String: Int64] {
  leakLock.lock(); defer { leakLock.unlock() }
  return ["created": leakCreated, "released": leakReleased]
}

private func leakResetCounters() {
  leakLock.lock(); defer { leakLock.unlock() }
  leakCreated = 0
  leakReleased = 0
}

// Fires when a "track" mode CVPixelBuffer is destroyed.
private let leakReleaseCallback: CVPixelBufferReleaseBytesCallback = { _, baseAddress in
  if let baseAddress = baseAddress {
    free(UnsafeMutableRawPointer(mutating: baseAddress))
  }
  leakLock.lock(); leakReleased += 1; leakLock.unlock()
}

/// A FlutterTexture that returns a CVPixelBuffer via the +1 contract.
///
/// mode:
///  - "plain": persistent IOSurface-backed CVPixelBuffer (minimal).
///  - "track": fresh malloc-backed CVPixelBuffer per copyPixelBuffer call, with
///    a release callback so created/released counts are tracked.
///  - "metal": mirrors thermion's MetalTextureWrapper exactly — builds the full
///    CVPixelBuffer + CVMetalTextureCache + CVMetalTexture + MTLTexture stack
///    (cache created with MaximumTextureAge:0) and flushes the cache on
///    unregister.
class LeakTexture: NSObject, FlutterTexture {
  let mode: String
  let width: Int
  let height: Int
  let persistentBuffer: CVPixelBuffer?

  // metal mode only
  private var cache: CVMetalTextureCache?
  private var cvTexture: CVMetalTexture?
  private var mtlTexture: MTLTexture?

  init(mode: String, width: Int, height: Int) {
    self.mode = mode
    self.width = width
    self.height = height
    let pb = (mode == "track") ? nil : LeakTexture.makeIOSurfaceBuffer(width: width, height: height)
    self.persistentBuffer = pb
    super.init()
    if mode.hasPrefix("metal"), let pb = pb {
      self.buildMetalStack(pixelBuffer: pb)
    }
  }

  // One long-lived cache per process — the documented CVMetalTextureCache usage.
  // Reused across every LeakTexture in "metal-sharedcache" mode so
  // CreateTextureFromImage isn't handed a freshly-created-and-dropped cache each
  // cycle (which is what leaks the IOSurface).
  private static var sharedCache: CVMetalTextureCache?
  private static let sharedCacheLock = NSLock()

  static func sharedMetalCache() -> CVMetalTextureCache? {
    sharedCacheLock.lock(); defer { sharedCacheLock.unlock() }
    if let c = sharedCache { return c }
    guard let device = MTLCreateSystemDefaultDevice() else { return nil }
    var c: CVMetalTextureCache?
    let attrs: [CFString: Any] = [kCVMetalTextureCacheMaximumTextureAgeKey: 0 as NSNumber]
    CVMetalTextureCacheCreate(kCFAllocatorDefault, attrs as CFDictionary, device, nil, &c)
    sharedCache = c
    return c
  }

  static func flushSharedMetalCache() {
    sharedCacheLock.lock(); defer { sharedCacheLock.unlock() }
    if let c = sharedCache { CVMetalTextureCacheFlush(c, 0) }
  }

  private func buildMetalStack(pixelBuffer: CVPixelBuffer) {
    let useShared = (mode == "metal-sharedcache")
    let c: CVMetalTextureCache? = useShared
      ? LeakTexture.sharedMetalCache()
      : {
        guard let device = MTLCreateSystemDefaultDevice() else { return nil }
        var local: CVMetalTextureCache?
        let attrs: [CFString: Any] = [kCVMetalTextureCacheMaximumTextureAgeKey: 0 as NSNumber]
        CVMetalTextureCacheCreate(kCFAllocatorDefault, attrs as CFDictionary, device, nil, &local)
        return local
      }()
    self.cache = c
    // "metal-cache" stops here: only the cache exists, no texture-from-image.
    guard mode != "metal-cache", let c = c else { return }
    var cvt: CVMetalTexture?
    CVMetalTextureCacheCreateTextureFromImage(
      kCFAllocatorDefault, c, pixelBuffer, [:] as CFDictionary,
      MTLPixelFormat.bgra8Unorm, width, height, 0, &cvt)
    self.cvTexture = cvt
    // "metal-cvtext" stops here: cache + CVMetalTexture, but no GetTexture.
    guard mode != "metal-cvtext", let cvt = cvt else { return }
    self.mtlTexture = CVMetalTextureGetTexture(cvt)
  }

  /// Mirrors MetalTextureWrapper.flushCache().
  func flushCache() {
    if let cache = cache { CVMetalTextureCacheFlush(cache, 0) }
  }

  static func makeIOSurfaceBuffer(width: Int, height: Int) -> CVPixelBuffer? {
    let attrs: [CFString: Any] = [
      kCVPixelBufferPixelFormatTypeKey: NSNumber(value: kCVPixelFormatType_32BGRA),
      kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
      kCVPixelBufferMetalCompatibilityKey: kCFBooleanTrue!,
      kCVPixelBufferOpenGLCompatibilityKey: kCFBooleanTrue!,
    ]
    var pb: CVPixelBuffer?
    let r = CVPixelBufferCreate(
      kCFAllocatorDefault, width, height,
      kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb)
    return r == kCVReturnSuccess ? pb : nil
  }

  static func makeTrackedBuffer(width: Int, height: Int) -> CVPixelBuffer? {
    let bytesPerRow = width * 4
    guard let backing = malloc(bytesPerRow * height) else { return nil }
    memset(backing, 128, bytesPerRow * height)
    var pb: CVPixelBuffer?
    let r = CVPixelBufferCreateWithBytes(
      kCFAllocatorDefault, width, height,
      kCVPixelFormatType_32BGRA, backing, bytesPerRow,
      leakReleaseCallback, nil,
      [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary,
      &pb)
    if r != kCVReturnSuccess { free(backing); return nil }
    leakLock.lock(); leakCreated += 1; leakLock.unlock()
    return pb
  }

  func copyPixelBuffer() -> Unmanaged<CVPixelBuffer>? {
    if mode == "track" {
      if let fresh = LeakTexture.makeTrackedBuffer(width: width, height: height) {
        return Unmanaged.passRetained(fresh)
      }
      return nil
    }
    return persistentBuffer.map { Unmanaged.passRetained($0) }
  }
}

public class LeakTexturePlugin: NSObject, FlutterPlugin {
  private let textures: FlutterTextureRegistry
  private var registered: [Int64: LeakTexture] = [:]

  public static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: "com.example.leak/texture", binaryMessenger: registrar.messenger)
    let instance = LeakTexturePlugin(textures: registrar.textures)
    registrar.addMethodCallDelegate(instance, channel: channel)
  }

  private init(textures: FlutterTextureRegistry) {
    self.textures = textures
    super.init()
  }

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    switch call.method {
    case "register":
      let width = args["width"] as? Int ?? 768
      let height = args["height"] as? Int ?? 576
      let mode = args["mode"] as? String ?? "plain"
      let tex = LeakTexture(mode: mode, width: width, height: height)
      let id = textures.register(tex)
      registered[Int64(id)] = tex
      result(Int64(id))
    case "frame":
      if let id = asId(args["id"]) { textures.textureFrameAvailable(id) }
      result(nil)
    case "unregister":
      if let id = asId(args["id"]) {
        textures.unregisterTexture(id)
        if let tex = registered.removeValue(forKey: id) {
          // "metal" flushes its own per-instance cache; "metal-sharedcache"
          // flushes the long-lived shared cache so aged IOSurface mappings are
          // evicted; the no-flush/cvtext/cache variants deliberately skip it.
          if tex.mode == "metal" { tex.flushCache() }
          else if tex.mode == "metal-sharedcache" { LeakTexture.flushSharedMetalCache() }
        }
      }
      result(nil)
    case "physFootprint":
      result(physFootprintBytes())
    case "counters":
      result(leakGetCounters())
    case "resetCounters":
      leakResetCounters()
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func asId(_ v: Any?) -> Int64? {
    if let i = v as? Int64 { return i }
    if let i = v as? Int { return Int64(i) }
    if let n = v as? NSNumber { return n.int64Value }
    return nil
  }

  private func physFootprintBytes() -> Int64 {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(
      MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let kerr = withUnsafeMutablePointer(to: &info) {
      $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
        task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
      }
    }
    return kerr == KERN_SUCCESS ? Int64(info.phys_footprint) : -1
  }
}
