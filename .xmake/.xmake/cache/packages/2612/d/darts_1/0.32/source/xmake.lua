            add_rules("mode.debug", "mode.release")
            target("darts")
                set_kind("$(kind)")
                add_files("darts.cpp", "src/darts.cc")
                add_includedirs(".", "include")
                add_headerfiles("darts.h", "include/darts.h")
                if is_plat("windows") and is_kind("shared") then
                    add_rules("utils.symbols.export_all", {export_classes = true})
                end
        