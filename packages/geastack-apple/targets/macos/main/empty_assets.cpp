// Only linked when the app has no generated asset table.
extern "C" bool gea_embedded_asset_lookup(const char *, const unsigned char **, unsigned long *)
{
    return false;
}
