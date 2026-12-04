add_rules("mode.release")

add_requires("librime 1.17.0")

target("rimebundle")
    set_kind("static")
    add_files("bundle.c")
    add_packages("librime")
