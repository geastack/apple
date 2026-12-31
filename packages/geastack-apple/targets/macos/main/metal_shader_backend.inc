#if GEA_SHADER_SECTION == 0
#include <spirv_msl.hpp>
#define GEA_EXPORT
#elif GEA_SHADER_SECTION == 1
using Compiler = spirv_cross::CompilerMSL;
#elif GEA_SHADER_SECTION == 2
        auto options=h.get_msl_options();
        options.set_msl_version(3,0);
        options.enable_decoration_binding=true;
        h.set_msl_options(options);
#elif GEA_SHADER_SECTION == 3
            if(u.name!=globals)throw runtime_error("Metal: unsupported uniform block "+u.name);
            bind(u,28);
            for(auto& r:h.get_active_buffer_ranges(u.id))
                activeDefaults.insert(h.get_member_name(u.base_type_id,r.index));
#elif GEA_SHADER_SECTION == 4
        if(samplers[stage].next>16)throw runtime_error("Metal exceeds 16 samplers in one stage");
#endif
