export declare const MTLPixelFormatInvalid: number
export declare const MTLPixelFormatBGRA8Unorm_sRGB: number
export declare const MTLPixelFormatDepth32Float: number
export declare const MTLPrimitiveTypeTriangle: number
export declare const MTLResourceStorageModeShared: number
export declare const MTLCompareFunctionLess: number

/** @gea-host-no-property-writes */
export declare function MTLCreateSystemDefaultDevice(): MTLDevice | null
/** @gea-host-no-property-writes */
export declare function MTLClearColorMake(red: number, green: number, blue: number, alpha: number): MTLClearColor

export interface MTLClearColor {
  red: number
  green: number
  blue: number
  alpha: number
}

export declare class MTLCompileOptions {
  private readonly __geaNativeObject: never
  constructor()
}

export declare class MTLDevice {
  private readonly __geaNativeObject: never
  newCommandQueue(): MTLCommandQueue | null
  newLibraryWithSourceOptionsError(source: string, options: MTLCompileOptions): MTLLibrary | null
  newBufferWithBytesLengthOptions(bytes: number[], length: number, options: number): MTLBuffer | null
  newRenderPipelineStateWithDescriptorError(descriptor: MTLRenderPipelineDescriptor): MTLRenderPipelineState | null
  newDepthStencilStateWithDescriptor(descriptor: MTLDepthStencilDescriptor): MTLDepthStencilState | null
}

export declare class MTLCommandQueue {
  private readonly __geaNativeObject: never
  commandBuffer(): MTLCommandBuffer | null
}

export declare class MTLCommandBuffer {
  private readonly __geaNativeObject: never
  renderCommandEncoderWithDescriptor(descriptor: MTLRenderPassDescriptor): MTLRenderCommandEncoder | null
  presentDrawable(drawable: MTLDrawable): void
  commit(): void
}

export declare class MTLLibrary {
  private readonly __geaNativeObject: never
  newFunctionWithName(name: string): MTLFunction | null
}

export declare class MTLFunction {
  private readonly __geaNativeObject: never
}

export declare class MTLRenderPipelineDescriptor {
  private readonly __geaNativeObject: never
  constructor()
  vertexFunction: MTLFunction | null
  fragmentFunction: MTLFunction | null
  readonly colorAttachments: MTLRenderPipelineColorAttachmentDescriptorArray
  depthAttachmentPixelFormat: number
}

export declare class MTLRenderPipelineColorAttachmentDescriptorArray {
  private readonly __geaNativeObject: never
  objectAtIndexedSubscript(index: number): MTLRenderPipelineColorAttachmentDescriptor
}

export declare class MTLRenderPipelineColorAttachmentDescriptor {
  private readonly __geaNativeObject: never
  pixelFormat: number
}

export declare class MTLRenderPipelineState {
  private readonly __geaNativeObject: never
}

export declare class MTLBuffer {
  private readonly __geaNativeObject: never
}

export declare class MTLDepthStencilDescriptor {
  private readonly __geaNativeObject: never
  constructor()
  depthCompareFunction: number
  depthWriteEnabled: boolean
}

export declare class MTLDepthStencilState {
  private readonly __geaNativeObject: never
}

export declare class MTLRenderCommandEncoder {
  private readonly __geaNativeObject: never
  setRenderPipelineState(pipelineState: MTLRenderPipelineState): void
  setDepthStencilState(depthStencilState: MTLDepthStencilState): void
  setVertexBufferOffsetAtIndex(buffer: MTLBuffer, offset: number, index: number): void
  setVertexBytesLengthAtIndex(bytes: number[], length: number, index: number): void
  drawPrimitivesVertexStartVertexCount(primitiveType: number, vertexStart: number, vertexCount: number): void
  endEncoding(): void
}

export declare class MTLRenderPassDescriptor {
  private readonly __geaNativeObject: never
}

export declare class MTLDrawable {
  private readonly __geaNativeObject: never
}
