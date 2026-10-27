#if canImport(Metal)
import CoreVideo
import Metal
import QuartzCore
import RemoteCore

#if canImport(MetalFX)
import MetalFX
#endif

/// Draws decoded 4:2:0 frames into a `CAMetalLayer`: the planes come in through a `CVMetalTextureCache` with no copy,
/// a fragment shader turns them into RGB, and when the picture is smaller than the layer, MetalFX's spatial scaler
/// upscales it. The host sends a smaller picture when the link can't carry a sharp full-size one (`RemoteHost`,
/// resolution steps), and the spatial scaler keeps text edges crisper than bilinear filtering does. (The temporal
/// scaler needs motion vectors and depth, which decoded video doesn't have.)
///
/// The layer covers only the video's aspect-fit rectangle, so a frame's pixels map onto the drawable one to one after
/// scaling. Frames render on a queue of their own, the newest replacing any not yet drawn, so the decoder never waits
/// for a drawable.
nonisolated final class MetalRenderer: @unchecked Sendable {
  enum Mode: String, Sendable {
    /// MetalFX's spatial scaler when the picture is smaller than the layer, bilinear otherwise.
    case metalFX = "MetalFX"
    /// Bilinear filtering only, to compare.
    case bilinear = "Bilinear"
  }

  let layer = CAMetalLayer()
  let mode: Mode
  private let device: MTLDevice
  private let queue: MTLCommandQueue
  private let cache: CVMetalTextureCache
  private let pipeline: MTLRenderPipelineState
  private let sampler: MTLSamplerState
  private let renderQueue = DispatchQueue(label: "dev.v57.remote.render", qos: .userInteractive)
  private let lock = NSLock()
  private var pending: CVPixelBuffer?
  private var outputSize: CGSize = .zero
  /// Frames still on the GPU; a third one waits instead of queueing more work behind the display.
  private let inFlight = DispatchSemaphore(value: 2)
  private var scaler: AnyObject?
  private var scalerKey: (input: CGSize, output: CGSize)?
  private var scaled: MTLTexture?
  private var rgb: MTLTexture?
  /// Whether the last frame went through MetalFX, for the stats.
  private(set) var upscales = false

  /// Nil where Metal isn't available, or MetalFX isn't when `mode` asks for it.
  init?(mode: Mode) {
    guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { return nil }
    if mode == .metalFX, !Self.supportsMetalFX(device) { return nil }
    var cache: CVMetalTextureCache?
    guard CVMetalTextureCacheCreate(nil, nil, device, nil, &cache) == kCVReturnSuccess, let cache,
      let library = try? device.makeLibrary(source: Self.shaders, options: nil)
    else { return nil }
    let descriptor = MTLRenderPipelineDescriptor()
    descriptor.vertexFunction = library.makeFunction(name: "fullscreen")
    descriptor.fragmentFunction = library.makeFunction(name: "ycbcr")
    descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
    let samplerDescriptor = MTLSamplerDescriptor()
    samplerDescriptor.minFilter = .linear
    samplerDescriptor.magFilter = .linear
    samplerDescriptor.sAddressMode = .clampToEdge
    samplerDescriptor.tAddressMode = .clampToEdge
    guard let pipeline = try? device.makeRenderPipelineState(descriptor: descriptor),
      let sampler = device.makeSamplerState(descriptor: samplerDescriptor)
    else { return nil }
    self.mode = mode
    self.device = device
    self.queue = queue
    self.cache = cache
    self.pipeline = pipeline
    self.sampler = sampler
    layer.device = device
    layer.pixelFormat = .bgra8Unorm
    // The scaled picture is blitted into the drawable.
    layer.framebufferOnly = false
    layer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
    layer.maximumDrawableCount = 3
    layer.isOpaque = true
  }

  static func supportsMetalFX(_ device: MTLDevice) -> Bool {
    #if canImport(MetalFX)
    MTLFXSpatialScalerDescriptor.supportsDevice(device)
    #else
    false
    #endif
  }

  /// The layer's size in pixels (main thread, on layout).
  func setOutputSize(_ size: CGSize) {
    let redraw = lock.withLock { () -> Bool in
      defer { outputSize = size }
      return outputSize != size
    }
    if redraw { renderQueue.async { [weak self] in self?.redrawLast() } }
  }

  private var last: CVPixelBuffer?

  /// Any thread.
  func present(_ buffer: CVPixelBuffer) {
    let schedule = lock.withLock { () -> Bool in
      defer { pending = buffer }
      return pending == nil
    }
    guard schedule else { return }
    renderQueue.async { [weak self] in
      guard let self, let buffer = self.lock.withLock({ () -> CVPixelBuffer? in
        defer { self.pending = nil }
        return self.pending
      }) else { return }
      self.render(buffer)
    }
  }

  private func redrawLast() {
    if let last { render(last) }
  }

  private func render(_ buffer: CVPixelBuffer) {
    last = buffer
    let output = lock.withLock { outputSize }
    let width = CVPixelBufferGetWidth(buffer)
    let height = CVPixelBufferGetHeight(buffer)
    guard output.width >= 1, output.height >= 1, width > 0, height > 0,
      let lumaRef = texture(buffer, plane: 0, format: .r8Unorm),
      let chromaRef = texture(buffer, plane: 1, format: .rg8Unorm),
      let luma = CVMetalTextureGetTexture(lumaRef), let chroma = CVMetalTextureGetTexture(chromaRef)
    else { return }
    let outWidth = Int(output.width.rounded())
    let outHeight = Int(output.height.rounded())
    if layer.drawableSize != CGSize(width: outWidth, height: outHeight) {
      layer.drawableSize = CGSize(width: outWidth, height: outHeight)
    }
    inFlight.wait()
    guard let drawable = layer.nextDrawable(), let commands = queue.makeCommandBuffer() else {
      inFlight.signal()
      return
    }
    var conversion = Self.conversion(for: buffer)
    let upscale = mode == .metalFX && (width < outWidth || height < outHeight)
    upscales = upscale
    if upscale, let rgb = rgbTexture(width: width, height: height),
      let (scaled, encodeScaler) = metalFX(input: rgb, width: outWidth, height: outHeight)
    {
      draw(into: rgb, commands: commands, luma: luma, chroma: chroma, conversion: &conversion)
      encodeScaler(commands)
      if let blit = commands.makeBlitCommandEncoder() {
        blit.copy(from: scaled, to: drawable.texture)
        blit.endEncoding()
      }
    } else {
      draw(into: drawable.texture, commands: commands, luma: luma, chroma: chroma, conversion: &conversion)
    }
    commands.present(drawable)
    // The cache's textures must outlive the GPU's use of them.
    commands.addCompletedHandler { [inFlight] _ in
      _ = (lumaRef, chromaRef)
      inFlight.signal()
    }
    commands.commit()
  }

  private func draw(
    into target: MTLTexture, commands: MTLCommandBuffer, luma: MTLTexture, chroma: MTLTexture,
    conversion: inout Conversion
  ) {
    let pass = MTLRenderPassDescriptor()
    pass.colorAttachments[0].texture = target
    pass.colorAttachments[0].loadAction = .dontCare
    pass.colorAttachments[0].storeAction = .store
    guard let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else { return }
    encoder.setRenderPipelineState(pipeline)
    encoder.setFragmentTexture(luma, index: 0)
    encoder.setFragmentTexture(chroma, index: 1)
    encoder.setFragmentSamplerState(sampler, index: 0)
    encoder.setFragmentBytes(&conversion, length: MemoryLayout<Conversion>.stride, index: 0)
    encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
    encoder.endEncoding()
  }

  private func texture(_ buffer: CVPixelBuffer, plane: Int, format: MTLPixelFormat) -> CVMetalTexture? {
    var texture: CVMetalTexture?
    let status = CVMetalTextureCacheCreateTextureFromImage(
      nil, cache, buffer, nil, format, CVPixelBufferGetWidthOfPlane(buffer, plane),
      CVPixelBufferGetHeightOfPlane(buffer, plane), plane, &texture)
    return status == kCVReturnSuccess ? texture : nil
  }

  /// The RGB picture at the stream's size, MetalFX's input.
  private func rgbTexture(width: Int, height: Int) -> MTLTexture? {
    if let rgb, rgb.width == width, rgb.height == height { return rgb }
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
    descriptor.usage = [.renderTarget, .shaderRead]
    descriptor.storageMode = .private
    rgb = device.makeTexture(descriptor: descriptor)
    return rgb
  }

  /// A spatial scaler from the stream's size to the layer's, and the texture it writes; rebuilt when either changes.
  private func metalFX(input: MTLTexture, width: Int, height: Int)
    -> (MTLTexture, (MTLCommandBuffer) -> Void)?
  {
    #if canImport(MetalFX)
    let inputSize = CGSize(width: input.width, height: input.height)
    let outputSize = CGSize(width: width, height: height)
    if scalerKey?.input != inputSize || scalerKey?.output != outputSize || scaler == nil {
      let descriptor = MTLFXSpatialScalerDescriptor()
      descriptor.inputWidth = input.width
      descriptor.inputHeight = input.height
      descriptor.outputWidth = width
      descriptor.outputHeight = height
      descriptor.colorTextureFormat = .bgra8Unorm
      descriptor.outputTextureFormat = .bgra8Unorm
      // The shader's output is gamma-encoded sRGB, not linear light.
      descriptor.colorProcessingMode = .perceptual
      guard let made = descriptor.makeSpatialScaler(device: device) else { return nil }
      let textureDescriptor = MTLTextureDescriptor.texture2DDescriptor(
        pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
      textureDescriptor.usage = made.outputTextureUsage
      textureDescriptor.storageMode = .private
      guard let texture = device.makeTexture(descriptor: textureDescriptor) else { return nil }
      remoteLog("viewer", "MetalFX \(input.width)×\(input.height) → \(width)×\(height)")
      scaler = made
      scaled = texture
      scalerKey = (inputSize, outputSize)
    }
    guard let scaler = scaler as? MTLFXSpatialScaler, let scaled else { return nil }
    return (
      scaled,
      { commands in
        scaler.colorTexture = input
        scaler.outputTexture = scaled
        scaler.encode(commandBuffer: commands)
      }
    )
    #else
    return nil
    #endif
  }

  /// Raw 8-bit Y, Cb, Cr to RGB: each output channel is a dot product with (y, cb, cr, 1).
  struct Conversion {
    var r: SIMD4<Float>
    var g: SIMD4<Float>
    var b: SIMD4<Float>
  }

  /// Video-range BT.709 (what ScreenCaptureKit and VideoToolbox write here) or BT.601 when the buffer says so.
  static func conversion(for buffer: CVPixelBuffer) -> Conversion {
    let matrix = CVBufferCopyAttachment(buffer, kCVImageBufferYCbCrMatrixKey, nil) as? String
    let is601 = matrix == (kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String)
    let full = CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
    // Y' = ys·y + yo; Cb = cs·cb + co; Cr likewise.
    let ys: Float = full ? 1 : 255 / 219
    let yo: Float = full ? 0 : -16 / 219
    let cs: Float = full ? 1 : 255 / 224
    let co: Float = full ? -128 / 255 : -128 / 224
    let (rv, gu, gv, bu): (Float, Float, Float, Float) =
      is601 ? (1.402, -0.344136, -0.714136, 1.772) : (1.5748, -0.187324, -0.468124, 1.8556)
    // R = Y' + rv·Cr; G = Y' + gu·Cb + gv·Cr; B = Y' + bu·Cb.
    return Conversion(
      r: SIMD4(ys, 0, rv * cs, yo + rv * co),
      g: SIMD4(ys, gu * cs, gv * cs, yo + (gu + gv) * co),
      b: SIMD4(ys, bu * cs, 0, yo + bu * co))
  }

  static let shaders = """
    #include <metal_stdlib>
    using namespace metal;

    struct Varyings { float4 position [[position]]; float2 uv; };
    struct Conversion { float4 r; float4 g; float4 b; };

    vertex Varyings fullscreen(uint id [[vertex_id]]) {
      float2 p = float2((id << 1) & 2, id & 2);
      Varyings out;
      out.position = float4(p * float2(2, -2) + float2(-1, 1), 0, 1);
      out.uv = p;
      return out;
    }

    fragment float4 ycbcr(Varyings in [[stage_in]], texture2d<float> luma [[texture(0)]],
                          texture2d<float> chroma [[texture(1)]], sampler s [[sampler(0)]],
                          constant Conversion &c [[buffer(0)]]) {
      float4 yuv = float4(luma.sample(s, in.uv).r, chroma.sample(s, in.uv).rg, 1);
      return float4(saturate(float3(dot(c.r, yuv), dot(c.g, yuv), dot(c.b, yuv))), 1);
    }
    """
}
#endif
