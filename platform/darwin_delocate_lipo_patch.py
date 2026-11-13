
# Python-Embedding: darwin_delocate_lipo_patch (appended by platform/darwin.sh, once)
#
# fuse_trees() fuses each pair of differing files with "lipo -create" and copies the file as it is
# when lipo refuses it for not being Mach-O. It recognized only the wording of lipo before Xcode 27
# ("can't figure out the architecture type of"); Xcode 27's lipo says "not a mach-o" and "no
# eligible inputs found", so every fuse of two wheels failed on their differing RECORD files.
# delocate issue 279, fixed in pull request 280 (not released as of delocate 0.13.0). This module
# global is read by fuse_trees() at call time, so redefining it here is enough; match() anchors at
# the start, as before.
_RE_LIPO_UNKNOWN_FILE_STDERR = re.compile(
    r"(?:fatal error: (?P<program>.+): "
    r"can't figure out the architecture type of: (?P<file>.+)\n"
    r"|(?:lipo: warning: not a mach-o .+\n)+"
    r"lipo: no eligible inputs found\n?)$"
)
