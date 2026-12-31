#pragma once
#include <dlfcn.h>
static bool embeddedAssetLookup(const char *path, const unsigned char **data, unsigned long *length)
{
	using Lookup = bool (*)(const char *, const unsigned char **, unsigned long *);
	static const Lookup lookup = reinterpret_cast<Lookup>(dlsym(RTLD_DEFAULT, "gea_embedded_asset_lookup"));
	return lookup != nullptr && lookup(path, data, length);
}
