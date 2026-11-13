# Prints the run paths (LC_RPATH) of a Mach-O file, one per line, from "otool -l" output: every
# architecture slice's, so a path may repeat. A path keeps its spaces; otool's " (offset N)" suffix
# is dropped. Used by plat_external_dependencies in darwin.sh.
$1 == "cmd" {
    in_rpath = ($2 == "LC_RPATH")
}
in_rpath && $1 == "path" {
    sub(/^ *path /, "")
    sub(/ \(offset [0-9]+\)$/, "")
    print
}
