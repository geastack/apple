// SPDX-License-Identifier: Apache-2.0
#pragma once
#include <cstdint>
#include <vector>

namespace gea::metal {
struct DrawState {
	std::uint32_t program, mode, count, first, indexBuffer, indexType, instances;
	std::uint32_t cullFace, frontFace, depthFunc, depthMask, colorMask;
	std::uint32_t eqRGB, eqAlpha, srcRGB, dstRGB, srcAlpha, dstAlpha;
	std::int32_t x, y, w, h;
	std::uint32_t scissor;
	std::int32_t sx, sy, sw, sh;
	float offsetFactor, offsetUnits, nearZ, farZ;
	float blendColor[4];
	std::uint32_t stencilFunc, stencilRef, stencilReadMask, stencilWriteMask, failOp, depthFailOp, passOp;
	std::uint32_t alphaToCoverage;
};
static_assert(sizeof(DrawState) == 43 * 4);

struct Attribute {
	std::uint32_t bufferId, components, type, normalized, stride, offset, divisor, integer;
};

struct Driver {
	const char *(*Error)();
	int (*Init)(void *, int, int, int);
	unsigned (*RaySupport)();
	int (*Resize)(int, int);
	int (*Program)(int, const char *, const char *);
	int (*PointProgram)(int, const char *, const char *, const char *);
	int (*DeleteProgram)(int);
	int (*Buffer)(int, int, const void *);
	int (*DeleteBuffer)(int);
	int (*Draw)(const DrawState *, const Attribute *, const float *, const void *, int, const void *, int, const int *);
	int (*Flush)();
	int (*Present)();
	int (*Storage)(int, unsigned, unsigned, unsigned, unsigned, unsigned, unsigned, unsigned);
	int (*Pixels)(int, unsigned, unsigned, unsigned, unsigned, unsigned, unsigned, unsigned, unsigned, unsigned, unsigned, const unsigned char *);
	int (*TexParameter)(int, unsigned, float);
	int (*GenerateMipmaps)(int);
	int (*DeleteTexture)(int);
	int (*BindFramebuffer)(unsigned, int);
	int (*Attach)(unsigned, unsigned, int, unsigned, unsigned);
	int (*DrawBuffers)(unsigned, const unsigned *);
	int (*ReadBuffer)(unsigned);
	int (*DeleteFramebuffer)(int);
	int (*Clear)(unsigned, float, float, float, float, float, unsigned, int, int, int, int, int);
	int (*CopyTexture)(int, unsigned, int, int, unsigned, int, int, unsigned, unsigned);
	int (*ReadPixels)(int, int, unsigned, unsigned, unsigned, unsigned, unsigned, unsigned char *);
	int (*QueueRead)(unsigned, int, int, unsigned, unsigned, unsigned, unsigned, unsigned, unsigned);
	int (*ResolveRead)(unsigned, unsigned, unsigned char *);
	int (*Blit)(int, int, int, int, int, int, int, int, unsigned, unsigned);
};

void install(Driver &driver);
int feedbackLayout(int key, const std::vector<int> &strides);
int fullscreenProgram(int key, const char *source, const char *entry);
void *lookup(const Driver &driver, const char *name);
}
