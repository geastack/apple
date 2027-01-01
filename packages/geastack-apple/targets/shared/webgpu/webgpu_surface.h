#pragma once
#include <cstdint>
#include <webgpu/webgpu.h>
static bool validWindow(std::uintptr_t window)
{
	return window != 0;
}

static WGPUSurface createSurface(WGPUInstance instance, std::uintptr_t windowHandle)
{
	WGPUSurfaceDescriptor descriptor = WGPU_SURFACE_DESCRIPTOR_INIT;
	WGPUSurfaceSourceMetalLayer source = WGPU_SURFACE_SOURCE_METAL_LAYER_INIT;
	source.layer = reinterpret_cast<void *>(static_cast<std::uintptr_t>(windowHandle));
	descriptor.nextInChain = &source.chain;
	return wgpuInstanceCreateSurface(instance, &descriptor);
}
