#import <AppKit/AppKit.h>
#import <CoreText/CoreText.h>

#include "font_registry.h"
#include "graphics/font.h"

#include <algorithm>
#include <cctype>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <memory>
#include <mutex>
#include <string>
#include <sys/stat.h>
#include <unordered_map>
#include <utility>
#include <vector>

namespace gea::macos {

namespace {

// Family name registry. Indexed by familyId; ids are handed out in the order
// the framework first asks for them. CSS family lookups all flow through
// generated::lookupFontFamily below.
//
// Construct-on-first-use, NOT namespace-scope globals: an app with a static
// `font-family` CSS rule (maps' device-fonts.css) registers it from a GLOBAL
// CONSTRUCTOR — the generated GeaPluginCppPreludeRegistration calls
// registerStaticFontFamilyRule → lookupFontFamily during dyld initializers,
// which may run BEFORE this translation unit's own initializers. With plain
// globals the unordered_map was still zeroed BSS at that point (max load
// factor 0 → __next_prime overflow_error → abort at launch), and locking the
// unconstructed mutex is UB. A function-local static is constructed on first
// use (thread-safe since C++11), so the registry is valid whenever reached.
struct FamilyRegistry {
	std::mutex lock;
	std::vector<std::string> names;
	std::unordered_map<std::string, int> byName;
};

FamilyRegistry &familyRegistry()
{
	static FamilyRegistry registry;
	return registry;
}

int registerFamily(const std::string &name)
{
	FamilyRegistry &registry = familyRegistry();
	std::scoped_lock guard(registry.lock);
	auto it = registry.byName.find(name);
	if (it != registry.byName.end()) return it->second;
	const int id = static_cast<int>(registry.names.size());
	registry.names.push_back(name);
	registry.byName.emplace(name, id);
	return id;
}

NSString *familyForId(int id)
{
	FamilyRegistry &registry = familyRegistry();
	std::scoped_lock guard(registry.lock);
	if (id < 0 || static_cast<size_t>(id) >= registry.names.size()) return nil;
	return [NSString stringWithUTF8String:registry.names[id].c_str()];
}

// Raw TTF/OTF bytes of the bundle's custom fonts, keyed by lowercased family
// name. The engine's runtime TTF rasterizer (GEA_EMBEDDED_TTF_RUNTIME_FONTS)
// bakes canvas glyph atlases from these via lookupRuntimeTtfFontForFamily —
// without it, ctx.fillText fell back to the builtin bitmap font and canvas
// labels (maps' place pins) rendered garbled. The byte buffers must live for
// the process lifetime: the rasterizer keeps stbtt_fontinfo pointers into
// them across atlas rebuilds. Construct-on-first-use for the same dyld-
// initializer-ordering reason as FamilyRegistry above.
using FontBytes = std::shared_ptr<const std::vector<std::uint8_t>>;
using FontNames = std::unordered_map<std::string, FontBytes>;

// One face of an @font-face family, with the weight the font file declares
// (OS/2 usWeightClass). A family authored once per weight keeps every face.
struct WeightedFace {
	int weight = 400;
	FontBytes bytes;
};
using FontFaces = std::unordered_map<std::string, std::vector<WeightedFace>>;

// The face CSS font matching would pick for `weight` (CSS Fonts 4, 5.2 step 4):
// 400 tries 500 then lighter then heavier; 500 tries 400 first; below 400
// prefers lighter faces, above 500 heavier ones, each nearest first.
FontBytes closestFace(const std::vector<WeightedFace> &faces, int weight)
{
	const WeightedFace *best = nullptr;
	auto rank = [weight](int candidate) {
		if (candidate == weight) return 0;
		const int distance = std::abs(candidate - weight);
		bool preferred;
		if (weight >= 400 && weight <= 500) {
			if (candidate >= weight && candidate <= 500) return distance;  // up to 500 first
			preferred = candidate < weight;
		} else {
			preferred = weight < 400 ? candidate < weight : candidate > weight;
		}
		return (preferred ? 1000 : 2000) + distance;
	};
	for (const auto &face : faces)
		if (!best || rank(face.weight) < rank(best->weight)) best = &face;
	return best ? best->bytes : FontBytes();
}

int declaredWeight(CTFontDescriptorRef desc)
{
	CTFontRef font = CTFontCreateWithFontDescriptor(desc, 12, nullptr);
	if (!font) return 400;
	int weight = 400;
	if (CFDataRef os2 = CTFontCopyTable(font, kCTFontTableOS2, kCTFontTableOptionNoOptions)) {
		if (CFDataGetLength(os2) >= 6) {
			const UInt8 *bytes = CFDataGetBytePtr(os2);
			const int value = (bytes[4] << 8) | bytes[5];
			if (value >= 1 && value <= 1000) weight = value;
		}
		CFRelease(os2);
	}
	CFRelease(font);
	return weight;
}

struct FontFile {
	struct stat stamp;
	FontBytes bytes;
};

struct TtfByteRegistry {
	std::mutex lock;
	FontNames byFamily;
	FontFaces byAlias;
	FontNames documentFonts;
	FontNames pendingFonts;
	std::unordered_map<std::string, FontFile> files;
};

TtfByteRegistry &ttfByteRegistry()
{
	static TtfByteRegistry registry;
	return registry;
}

std::string lowercased(const std::string &value)
{
	std::string out = value;
	std::transform(out.begin(), out.end(), out.begin(), [](unsigned char c) { return static_cast<char>(std::tolower(c)); });
	return out;
}

bool softwareTextMeasurement = false;

bool registerTtfBytesForFamily(NSString *path, NSArray<NSString *> *aliases)
{
	NSData *data = [NSData dataWithContentsOfFile:path];
	if (data.length == 0) return false;
	CTFontDescriptorRef desc = CTFontManagerCreateFontDescriptorFromData((__bridge CFDataRef)data);
	if (!desc) return false;
	CFStringRef family = (CFStringRef)CTFontDescriptorCopyAttribute(desc, kCTFontFamilyNameAttribute);
	const int weight = declaredWeight(desc);
	CFRelease(desc);
	if (!family) return false;
	char buf[256] = {0};
	const bool ok = CFStringGetCString(family, buf, sizeof(buf), kCFStringEncodingUTF8);
	CFRelease(family);
	if (!ok || !buf[0]) return false;
	const auto *bytes = static_cast<const std::uint8_t *>(data.bytes);
	TtfByteRegistry &registry = ttfByteRegistry();
	std::scoped_lock guard(registry.lock);
	// First face wins (e.g. Inter-Regular before other weights of the family):
	// the runtime rasterizer keys on the family alone.
	auto font = std::make_shared<const std::vector<std::uint8_t>>(bytes, bytes + data.length);
	registry.byFamily.emplace(lowercased(buf), font);
	for (NSString *alias in aliases) registry.byAlias[alias.UTF8String].push_back({weight, font});
	return true;
}

}  // namespace

// Non-anonymous accessor for the generated-hook namespace below: resolve a
// framework familyId to the bundled TTF bytes feeding the runtime rasterizer.
const std::uint8_t *runtimeTtfBytesForFamilyId(int familyId, unsigned long *length)
{
	if (length) *length = 0;
	NSString *family = familyForId(familyId);
	if (!family || family.length == 0) return nullptr;
	TtfByteRegistry &registry = ttfByteRegistry();
	std::scoped_lock guard(registry.lock);
	const auto key = lowercased(family.UTF8String);
	const auto document = registry.documentFonts.find(key);
	const auto alias = registry.byAlias.find(key);
	const auto fallback = registry.byFamily.find(key);
	// The runtime rasterizer keys on the family alone: give it the regular face.
	const FontBytes aliasFace = alias != registry.byAlias.end() ? closestFace(alias->second, 400) : FontBytes();
	const auto *font = document != registry.documentFonts.end() ? document->second.get()
	    : aliasFace ? aliasFace.get()
	    : fallback != registry.byFamily.end() ? fallback->second.get() : nullptr;
	if (!font) return nullptr;
	if (length) *length = font->size();
	return font->data();
}

static NSFont *self_resolveFont(int fontId, int sizePx, int weight, int stretch)
{
	NSString *family = familyForId(fontId);
	const CGFloat size = std::clamp(sizePx > 0 ? sizePx : 13, 1, 4096);
	if (!family || family.length == 0) return [NSFont systemFontOfSize:size];
	NSString *lower = family.lowercaseString;
	if ([lower isEqualToString:@"-apple-system"] || [lower isEqualToString:@"system-ui"] ||
	    [lower isEqualToString:@"blinkmacsystemfont"] || [lower hasPrefix:@".applesystemuifont"] ||
	    [lower hasPrefix:@".sf"] || [lower isEqualToString:@"san francisco"] ||
	    [lower isEqualToString:@"sf pro"] || [lower isEqualToString:@"sf pro text"]) {
		const CGFloat nativeWeight = weight <= 400 ? (weight - 400) / 1000.0 : (weight - 400) / 800.0;
		return [NSFont systemFontOfSize:size weight:nativeWeight];
	}
	FontBytes alias;
	{
		TtfByteRegistry &registry = ttfByteRegistry();
		std::scoped_lock guard(registry.lock);
		auto match = registry.byAlias.find(lower.UTF8String);
		if (match != registry.byAlias.end()) alias = closestFace(match->second, weight);
	}
	CTFontDescriptorRef descriptor = nullptr;
	if (alias) {
		NSData *data = [NSData dataWithBytes:alias->data() length:alias->size()];
		descriptor = CTFontManagerCreateFontDescriptorFromData((__bridge CFDataRef)data);
	}
	if (!descriptor) {
		NSDictionary *baseAttributes = @{ (__bridge NSString *)kCTFontFamilyNameAttribute: family };
		descriptor = CTFontDescriptorCreateWithAttributes((__bridge CFDictionaryRef)baseAttributes);
		alias.reset();
	}
	CTFontRef base = CTFontCreateWithFontDescriptor(descriptor, size, nullptr);
	CFRelease(descriptor);
	if (!base) return [NSFont systemFontOfSize:size];
	NSMutableDictionary *variation = [NSMutableDictionary dictionary];
	CFArrayRef axes = CTFontCopyVariationAxes(base);
	if (axes) {
		for (NSDictionary *axis in (__bridge NSArray *)axes) {
			NSNumber *identifier = axis[(__bridge NSString *)kCTFontVariationAxisIdentifierKey];
			const uint32_t tag = identifier.unsignedIntValue;
			if (tag != 0x77676874 && tag != 0x77647468) continue; // wght / wdth
			const double requested = tag == 0x77676874 ? weight : stretch / 10.0;
			const double minimum = [axis[(__bridge NSString *)kCTFontVariationAxisMinimumValueKey] doubleValue];
			const double maximum = [axis[(__bridge NSString *)kCTFontVariationAxisMaximumValueKey] doubleValue];
			variation[identifier] = @(std::clamp(requested, minimum, maximum));
		}
		CFRelease(axes);
	}
	// A static @font-face names an exact face. A weight lookup by family
	// could substitute a different file from the same installed family.
	if (alias && variation.count == 0) return (__bridge_transfer NSFont *)base;
	NSMutableDictionary *attributes = [NSMutableDictionary dictionary];
	if (variation.count) attributes[(__bridge NSString *)kCTFontVariationAttribute] = variation;
	else attributes[(__bridge NSString *)kCTFontTraitsAttribute] = @{
		(__bridge NSString *)kCTFontWeightTrait: @((weight - 400) / 800.0)
	};
	CTFontDescriptorRef adjustment = CTFontDescriptorCreateWithAttributes((__bridge CFDictionaryRef)attributes);
	CTFontRef selected = CTFontCreateCopyWithAttributes(base, size, nullptr, adjustment);
	CFRelease(adjustment); CFRelease(base);
	return selected ? (__bridge_transfer NSFont *)selected : [NSFont systemFontOfSize:size];
}

NSFont *fontForId(int fontId, int sizePx, int weight, int stretch)
{
	weight = std::clamp(weight, 1, 1000);
	stretch = std::clamp(stretch, 1, 32767);
	sizePx = std::clamp(sizePx > 0 ? sizePx : 13, 1, 4096);
	static NSMutableDictionary<NSString *, NSFont *> *cache = [NSMutableDictionary dictionary];
	NSString *key = [NSString stringWithFormat:@"%d:%d:%d:%d", fontId, sizePx, weight, stretch];
	@synchronized(cache) { NSFont *hit = cache[key]; if (hit) return hit; }
	NSFont *selected = self_resolveFont(fontId, sizePx, weight, stretch);
	if (selected) { @synchronized(cache) { if (cache.count >= 1024) [cache removeAllObjects]; cache[key] = selected; } }
	return selected;
}

NSFont *fontForId(int fontId, int sizePx) { return fontForId(fontId, sizePx, 400, 1000); }

void useSoftwareTextMeasurement()
{
	softwareTextMeasurement = true;
}

bool usesSoftwareTextMeasurement() { return softwareTextMeasurement; }

int registerCustomTtfDirectory(NSString *directoryPath)
{
	NSFileManager *fm = [NSFileManager defaultManager];
	BOOL isDir = NO;
	if (![fm fileExistsAtPath:directoryPath isDirectory:&isDir] || !isDir) return 0;
	NSArray<NSString *> *entries = [fm contentsOfDirectoryAtPath:directoryPath error:nil];
	NSString *aliasPath = [directoryPath.stringByDeletingLastPathComponent stringByAppendingPathComponent:@"font-aliases.json"];
	NSData *aliasData = [NSData dataWithContentsOfFile:aliasPath];
	NSDictionary *aliases = aliasData ? [NSJSONSerialization JSONObjectWithData:aliasData options:0 error:nil] : nil;
	NSMutableDictionary<NSString *, NSMutableArray<NSString *> *> *aliasesByFile = [NSMutableDictionary dictionary];
	if ([aliases isKindOfClass:NSDictionary.class]) {
		for (NSString *alias in aliases) {
			// One filename, or every face of a family declared once per weight.
			id entry = aliases[alias];
			NSArray *filenames = [entry isKindOfClass:NSArray.class] ? entry : entry ? @[ entry ] : @[];
			for (NSString *filename in filenames) {
				if (![filename isKindOfClass:NSString.class]) continue;
				if (!aliasesByFile[filename]) aliasesByFile[filename] = [NSMutableArray array];
				[aliasesByFile[filename] addObject:alias];
			}
		}
	}
	int count = 0;
	for (NSString *name in entries) {
		NSString *lower = name.lowercaseString;
		if (![lower hasSuffix:@".ttf"] && ![lower hasSuffix:@".otf"]) continue;
		NSString *path = [directoryPath stringByAppendingPathComponent:name];
		registerTtfBytesForFamily(path, aliasesByFile[name]);
		CFErrorRef err = NULL;
		CFURLRef url = (__bridge CFURLRef)[NSURL fileURLWithPath:path];
		if (CTFontManagerRegisterFontsForURL(url, kCTFontManagerScopeProcess, &err)) {
			count++;
		} else if (err) {
			NSError *e = (__bridge_transfer NSError *)err;
			// kCTFontManagerErrorAlreadyRegistered == 105 — fine on rebuilds.
			if (e.code != 105) {
				NSLog(@"[gea] failed to register font %@: %@", name, e.localizedDescription);
			}
		}
	}
	return count;
}

extern "C" void gea_macos_begin_runtime_fonts()
{
	auto &registry = ttfByteRegistry();
	std::scoped_lock guard(registry.lock);
	registry.pendingFonts.clear();
}

extern "C" bool gea_macos_register_runtime_font(const char *path, const char *family)
{
	struct stat stamp{};
	if (!family || !*family || stat(path, &stamp) != 0 || !S_ISREG(stamp.st_mode) ||
	    stamp.st_size <= 0 || stamp.st_size > 16 * 1024 * 1024) return false;
	auto &registry = ttfByteRegistry();
	std::scoped_lock guard(registry.lock);
	const auto existing = registry.files.find(path);
	FontBytes bytes;
	if (existing != registry.files.end()) {
		const auto &old = existing->second.stamp;
		if (old.st_dev == stamp.st_dev && old.st_ino == stamp.st_ino &&
		    old.st_size == stamp.st_size && old.st_ctimespec.tv_sec == stamp.st_ctimespec.tv_sec &&
		    old.st_ctimespec.tv_nsec == stamp.st_ctimespec.tv_nsec) {
			bytes = existing->second.bytes;
		}
	}
	if (!bytes) {
		NSString *filename = [NSString stringWithUTF8String:path];
		NSData *data = filename ? [NSData dataWithContentsOfFile:filename] : nil;
		if (data.length != static_cast<NSUInteger>(stamp.st_size)) return false;
		CTFontDescriptorRef descriptor = CTFontManagerCreateFontDescriptorFromData((__bridge CFDataRef)data);
		if (!descriptor) return false;
		CFRelease(descriptor);
		const auto *begin = static_cast<const std::uint8_t *>(data.bytes);
		bytes = std::make_shared<const std::vector<std::uint8_t>>(begin, begin + data.length);
		if (registry.files.size() >= 32) registry.files.clear();
		registry.files.insert_or_assign(path, FontFile{stamp, bytes});
	}
	registry.pendingFonts.emplace(lowercased(family), bytes);
	return true;
}

extern "C" void gea_macos_commit_runtime_fonts()
{
	auto &registry = ttfByteRegistry();
	std::scoped_lock guard(registry.lock);
	if (registry.documentFonts != registry.pendingFonts) {
		// The old tree is gone. Release glyph slots before dropping their byte buffers.
		gea::framework::graphics::FontRegistry::invalidateRuntimeFonts();
		registry.documentFonts.swap(registry.pendingFonts);
	}
	registry.pendingFonts.clear();
}

}  // namespace gea::macos

// Strong overrides of the framework's weak font-lookup hooks for the AppKit
// renderer. The Thermalright target uses Gea's generated raster font atlas
// instead, so these host-font overrides must stay out of that build.
#if !GEA_MACOS_THERMALRIGHT_DISPLAY_TARGET
namespace gea::framework::graphics::generated {

int lookupFontFamily(const char *family)
{
	if (!family || !family[0]) return -1;
	return gea::macos::registerFamily(std::string(family));
}

const RasterizedFontData *lookupFontForFamily(int, int) { return nullptr; }
const RasterizedFontData *lookupFont(int) { return nullptr; }
void ensureLinked() {}

// Feeds the engine's runtime TTF rasterizer (canvas ctx.fillText). AppKit
// text nodes never come through here — they resolve native NSFonts via
// fontForId above.
const std::uint8_t *lookupRuntimeTtfFontForFamily(int familyId, unsigned long *length)
{
	return gea::macos::runtimeTtfBytesForFamilyId(familyId, length);
}

}  // namespace gea::framework::graphics::generated
#endif

namespace gea::macos {

// Choose a line-break mode that breaks AT word boundaries when possible,
// falling back to mid-character when an unbreakable run is wider than the
// available width. The renderer and the measurement path share this logic
// so AppKit's render geometry always matches the framework's measurement.
// The width of the widest whitespace-separated word of `text`, set in `font`
// with `kern`. Shaping is the expensive part, and the renderer asks again for
// every text field on every sync, so the answer is kept: it depends only on the
// text and its font, never on the box it is fitted to.
static CGFloat widestWordWidth(NSString *text, NSFont *font, CGFloat kern)
{
	static NSCache<NSString *, NSNumber *> *cache = [] {
		NSCache *created = [[NSCache alloc] init];
		created.countLimit = 4096;
		return created;
	}();
	NSString *key = [NSString stringWithFormat:@"%@\x1f%.3f\x1f%.4f\x1f%@", font.fontName, font.pointSize, kern, text];
	if (NSNumber *cached = [cache objectForKey:key]) return cached.doubleValue;
	NSDictionary *probeAttrs = kern != 0 ? @{ NSFontAttributeName: font, NSKernAttributeName: @(kern) }
	                                     : @{ NSFontAttributeName: font };
	CGFloat widest = 0;
	NSArray<NSString *> *chunks = [text componentsSeparatedByCharactersInSet:
	    [NSCharacterSet whitespaceAndNewlineCharacterSet]];
	for (NSString *chunk in chunks) {
		if (chunk.length == 0) continue;
		widest = std::max<CGFloat>(widest, [chunk sizeWithAttributes:probeAttrs].width);
	}
	[cache setObject:@(widest) forKey:key];
	return widest;
}

NSLineBreakMode lineBreakModeForText(NSString *text, NSFont *font, CGFloat maxWidth, CGFloat kern)
{
	if (maxWidth <= 0 || text.length == 0 || !font) return NSLineBreakByWordWrapping;
	// Check each whitespace-separated chunk. If even one "word" wouldn't fit
	// on a line by itself, word-wrap can't help us — we'd render that word
	// overflowing the field width and the parent tile's overflow:hidden would
	// clip it mid-glyph with no indication. Char-wrap breaks inside the word
	// so all of it stays visible.
	return widestWordWidth(text, font, kern) > maxWidth ? NSLineBreakByCharWrapping : NSLineBreakByWordWrapping;
}

}  // namespace gea::macos

// Host text-measurement hook for the AppKit renderer. The Thermalright target
// has no AppKit text renderer; it wants the framework's generated-font metrics.
#if !GEA_MACOS_THERMALRIGHT_DISPLAY_TARGET
static bool measureNativeText(const char *text,
                                      int maxWidth,
                                      int fontId,
                                      int fontSize, int fontWeight, int fontStretch, int lineHeight,
                                      int letterSpacing,
                                      int *outWidth,
                                      int *outHeight)
{
	if (gea::macos::softwareTextMeasurement || !outWidth || !outHeight) return false;
	if (!text || !text[0]) {
		*outWidth = 0;
		*outHeight = 0;
		return true;
	}

	// Memoize by (text, maxWidth, fontId, fontSize): the layout engine re-measures
	// EVERY text node on EVERY layout pass, and a pass now runs on every
	// interaction. NSAttributedString boundingRectWithSize:/sizeWithAttributes:
	// dominated the interaction profile; the inputs fully determine the result,
	// so a cache turns repeat measurements (the stable note list) into O(1).
	static std::mutex measureLock;
	static std::unordered_map<std::string, std::pair<int, int>> measureCache;
	std::string key;
	key.reserve(std::strlen(text) + 24);
	key.append(text);
	key.push_back('\x1f');
	key.append(std::to_string(maxWidth));
	key.push_back('\x1f');
	key.append(std::to_string(fontId));
	key.push_back('\x1f');
	key.append(std::to_string(fontSize));
	key.push_back('\x1f'); key.append(std::to_string(fontWeight));
	key.push_back('\x1f'); key.append(std::to_string(fontStretch));
	key.push_back('\x1f'); key.append(std::to_string(lineHeight));
	key.push_back('\x1f'); key.append(std::to_string(letterSpacing));
	{
		std::scoped_lock guard(measureLock);
		auto it = measureCache.find(key);
		if (it != measureCache.end()) {
			*outWidth = it->second.first;
			*outHeight = it->second.second;
			return true;
		}
	}

	NSFont *font = gea::macos::fontForId(fontId, fontSize, fontWeight, fontStretch);
	if (!font) return false;
	NSString *str = [NSString stringWithUTF8String:text] ?: @"";
	const CGFloat boundedMax = maxWidth > 0 ? maxWidth : CGFLOAT_MAX;
	NSMutableParagraphStyle *paragraph = [[NSMutableParagraphStyle alloc] init];
	paragraph.lineBreakMode = gea::macos::lineBreakModeForText(str, font, boundedMax, gea::macos::letterSpacingKern(letterSpacing));
	if (lineHeight > 0) { paragraph.minimumLineHeight = lineHeight; paragraph.maximumLineHeight = lineHeight; }
	NSMutableDictionary *attrs = [NSMutableDictionary dictionaryWithDictionary:@{
		NSFontAttributeName: font,
		NSParagraphStyleAttributeName: paragraph,
	}];
	// CSS letter-spacing: the renderer draws with the same kern attribute
	// (gea::macos::letterSpacingKern), which CoreText adds after every glyph.
	if (letterSpacing != 0) attrs[NSKernAttributeName] = @(gea::macos::letterSpacingKern(letterSpacing));
	NSAttributedString *attributed = [[NSAttributedString alloc] initWithString:str attributes:attrs];
	// Measure with the exact call the renderer draws with: GeaTextCell's
	// drawInteriorWithFrame: draws the attributed string with
	// drawWithRect:options: (line-fragment origin, font leading) and no cell
	// padding. NSTextFieldCell's cellSizeForBounds: adds its own inset (4px
	// wide, 1px tall at 11px) that the drawing never uses, so centered text
	// landed 2px left of its box's center.
	const NSRect used = [attributed boundingRectWithSize:NSMakeSize(boundedMax, CGFLOAT_MAX)
	                                             options:NSStringDrawingUsesLineFragmentOrigin | NSStringDrawingUsesFontLeading];
	*outWidth = static_cast<int>(std::ceil(used.size.width));
	*outHeight = static_cast<int>(std::ceil(used.size.height));
	{
		std::scoped_lock guard(measureLock);
		if (measureCache.size() > 8192) measureCache.clear();  // bound unbounded growth
		measureCache.emplace(std::move(key), std::make_pair(*outWidth, *outHeight));
	}
	return true;
}
// Readiness must reject CoreText's successful system fallback for a missing face.
extern "C" bool gea_host_packaged_font_available(int familyId)
{
 unsigned long length = 0;
 if (!gea::macos::runtimeTtfBytesForFamilyId(familyId, &length) || !length) return false;
 NSString *requested = gea::macos::familyForId(familyId);
 NSFont *selected = gea::macos::fontForId(familyId, 14, 400, 1000);
 if (!requested || !selected || ![selected.familyName isEqualToString:requested]) return false;
 const UniChar characters[] = {'A', 0x00b5};
 CGGlyph glyphs[2] = {};
 return CTFontGetGlyphsForCharacters((__bridge CTFontRef)selected, characters, glyphs, 2)
   && glyphs[0] != 0 && glyphs[1] != 0;
}
extern "C" bool gea_host_measure_text(const char *text, int maxWidth, int fontId, int fontSize, int *width, int *height)
{ return measureNativeText(text, maxWidth, fontId, fontSize, 400, 1000, 0, 0, width, height); }
extern "C" bool gea_host_measure_text_with_style(const char *text, int maxWidth, int fontId, int fontSize, int weight, int lineHeight, int *width, int *height)
{ return measureNativeText(text, maxWidth, fontId, fontSize, weight, 1000, lineHeight, 0, width, height); }
extern "C" bool gea_host_measure_text_with_variations(const char *text, int maxWidth, int fontId, int fontSize, int weight, int stretch, int lineHeight, int *width, int *height)
{ return measureNativeText(text, maxWidth, fontId, fontSize, weight, stretch, lineHeight, 0, width, height); }
extern "C" bool gea_host_measure_text_with_spacing(const char *text, int maxWidth, int fontId, int fontSize, int weight, int stretch, int lineHeight, int letterSpacing, int *width, int *height)
{ return measureNativeText(text, maxWidth, fontId, fontSize, weight, stretch, lineHeight, letterSpacing, width, height); }
#endif
