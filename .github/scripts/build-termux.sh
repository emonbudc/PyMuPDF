#!/bin/bash
# Build pymupdf-lite wheel inside Termux (Android aarch64/bionic).
# Runs INSIDE termux/termux-docker:aarch64 container on GitHub Actions.
# PDF only, no OCR/tesseract. AGPL-3.0, personal use artifact.
# Android patches adapted from community build script in
# termux/termux-packages issue #18393 (PyMuPDF 1.28.0 / Python 3.14).
set -euo pipefail

export CC=clang CXX=clang++ LD=clang AR=llvm-ar NM=llvm-nm RANLIB=llvm-ranlib STRIP=llvm-strip
SRC=/src
OUT=/out
WORK="$HOME/build"
MU_VER=1.28.7
mkdir -p "$WORK" "$OUT"

echo "== environment =="
uname -m; python3 --version || true

echo "== pkg install =="
pkg update -y
pkg install -y python clang llvm libllvm make swig git binutils patchelf pkg-config
python3 --version; clang --version | head -1; swig -version | head -2
pip install --upgrade pip pipcl libclang
ls "$PREFIX"/lib/libclang* 2>/dev/null || echo "no libclang in PREFIX/lib"
python3 -c "import clang.cindex; print(clang.cindex.Index.create())" || echo "clang.cindex Index.create failed (will patch library path)"

echo "== copy fork source =="
rm -rf "$WORK/pymupdf"
cp -r "$SRC" "$WORK/pymupdf"
cd "$WORK/pymupdf"
rm -rf .git

echo "== clone mupdf $MU_VER =="
if [ ! -d "$WORK/mupdf/.git" ]; then
  git clone --depth 1 --branch "$MU_VER" https://github.com/ArtifexSoftware/mupdf.git "$WORK/mupdf"
  cd "$WORK/mupdf"
  git submodule update --init --depth 1 --recursive
fi
MU_DIR="$WORK/mupdf"
PY_DIR="$WORK/pymupdf"

patch_file() {
  local f="$1" old="$2" new="$3"
  if python3 -c "import sys; sys.exit(0 if sys.argv[2] in open(sys.argv[1]).read() else 1)" "$f" "$new"; then
    echo "  already patched: $f"
  elif grep -qF "$old" "$f"; then
    python3 - "$f" "$old" "$new" <<'PYEOF'
import sys
f, old, new = sys.argv[1], sys.argv[2], sys.argv[3]
s = open(f, encoding='utf-8').read()
assert old in s, f"marker not found in {f}"
open(f, 'w', encoding='utf-8').write(s.replace(old, new, 1))
print(f"  patched: {f}")
PYEOF
  else
    echo "  WARNING marker not found, skipping: $f"
  fi
}

echo "== Android patches (mupdf wrap generator) =="
# A: state.py add self.android
patch_file "$MU_DIR/scripts/wrap/state.py" \
"        self.linux = self.os_name == 'Linux'
        self.macos = self.os_name == 'Darwin'" \
"        self.linux = self.os_name == 'Linux'
        self.android = self.os_name == 'Android'
        self.macos = self.os_name == 'Darwin'"
# B: parse.py FIELD_DECL anonymous union descent (clang 21)
patch_file "$MU_DIR/scripts/wrap/parse.py" \
"    if cursor.type.kind in (state.clang.cindex.TypeKind.TYPEDEF, state.clang.cindex.TypeKind.ELABORATED):
        cursor2 = cursor.underlying_typedef_type.get_declaration()
    else:
        cursor2 = cursor" \
"    if cursor.kind == state.clang.cindex.CursorKind.FIELD_DECL:
        cursor2 = cursor.type.get_declaration()
    elif cursor.type.kind in (state.clang.cindex.TypeKind.TYPEDEF, state.clang.cindex.TypeKind.ELABORATED):
        cursor2 = cursor.underlying_typedef_type.get_declaration()
    else:
        cursor2 = cursor"
# C: cpp.py prefix handling linux||macos -> +android
patch_file "$MU_DIR/scripts/wrap/cpp.py" \
"            if state.state_.linux or state.state_.macos:" \
"            if state.state_.linux or state.state_.macos or state.state_.android:"
patch_file "$MU_DIR/scripts/wrap/cpp.py" \
"            if state.state_.macos:" \
"            if state.state_.macos or state.state_.android:"
# D: __main__.py soname linking linux -> +android
patch_file "$MU_DIR/scripts/wrap/__main__.py" \
"                        if state.state_.linux and so_version:" \
"                        if (state.state_.linux or state.state_.android) and so_version:"
patch_file "$MU_DIR/scripts/wrap/__main__.py" \
"                        if so_version and state.state_.linux:" \
"                        if so_version and (state.state_.linux or state.state_.android):"

echo "== Android patch (pymupdf setup.py soname) =="
grep -n "^linux = \|^openbsd = \|get_soname" "$PY_DIR/setup.py" | head
python3 - "$PY_DIR/setup.py" <<'PYEOF'
import re, sys
f = sys.argv[1]
s = open(f, encoding='utf-8').read()
if '_get_soname' not in s:
    helper = '''
android = sys.platform == 'android'

def _get_soname(path):
    """pipcl.get_soname() equivalent that also works on Android/bionic."""
    import subprocess as _sp
    if os.path.isfile(path):
        try:
            cp = _sp.run(f'objdump -p {path} | grep SONAME', shell=1,
                         capture_output=1, text=1, check=0)
            m = re.search(r'SONAME\\s+(\\S+)', cp.stdout or '')
            if m:
                cand = os.path.join(os.path.dirname(path), m.group(1))
                if os.path.exists(cand):
                    return cand
        except Exception:
            pass
    return path
'''
    # insert after the linux/openbsd platform definitions
    m = re.search(r"(?m)^import pipcl\n", s)
    assert m, "import pipcl not found in setup.py"
    s = s[:m.end()] + helper + s[m.end():]
    s = s.replace('pipcl.get_soname(', '_get_soname(')
    open(f, 'w', encoding='utf-8').write(s)
    print("  patched setup.py soname handling")
else:
    print("  setup.py already patched")
PYEOF

# G: disable mupdf autovenv (it hides system libclang/pipcl)
sed -i -e '/^autovenv\.enter()$/d' "$MU_DIR/scripts/wrap/__main__.py"
grep -n "autovenv" "$MU_DIR/scripts/wrap/__main__.py" | head -3 || true

echo "== PDF-only trim (config.h) =="
CFG="$MU_DIR/include/mupdf/fitz/config.h"
for feat in XPS CBZ HTML FB2 MOBI EPUB OFFICE; do
  sed -i "s|/\* #define FZ_ENABLE_${feat} 1 \*/|#define FZ_ENABLE_${feat} 0|" "$CFG"
done
grep -n "FZ_ENABLE_.* 0" "$CFG" || true

echo "== build wheel =="
export PYMUPDF_SETUP_MUPDF_BUILD="$MU_DIR"
export PYMUPDF_SETUP_SWIG="$(command -v swig)"
export PYMUPDF_SETUP_MUPDF_TESSERACT=0
export PYMUPDF_SETUP_MUPDF_BUILD_TYPE=release
export PYMUPDF_SETUP_MUPDF_OVERWRITE_CONFIG=0
export CFLAGS="-O2" CXXFLAGS="-O2"
# link Android log lib if referenced
export LDFLAGS="-llog"
export MUPDF_NO_AUTOVENV=1
cd "$PY_DIR"
echo "diag: PREFIX=$PREFIX"
(cd "$MU_DIR" && python3 -c "import clang.cindex; print('diag index', clang.cindex.Index.create())") || echo "diag index FAILED in mupdf dir"
pip wheel . --no-deps --no-build-isolation -w "$WORK/wheelout" -v
ls -lh "$WORK/wheelout"

echo "== install + smoke test =="
WHEEL=$(ls "$WORK/wheelout"/*.whl | head -1)
pip install --force-reinstall --no-deps "$WHEEL"
python3 - <<'PY'
import os, pymupdf
T=os.path.expanduser("~/t.pdf")
print("pymupdf", pymupdf.__version__ if hasattr(pymupdf, '__version__') else pymupdf.VersionBind)
doc = pymupdf.open()
page = doc.new_page()
page.insert_text((72, 72), "Hello PyMuPDF on Termux aarch64!")
assert "Hello PyMuPDF" in page.get_text()
pix = page.get_pixmap(dpi=72)
assert pix.width > 0
# merge/split/password
doc2 = pymupdf.open()
doc2.new_page()
doc.insert_pdf(doc2)
assert doc.page_count == 2
doc.save(T, encryption=pymupdf.PDF_ENCRYPT_AES_256,
         owner_pw="owner", user_pw="user")
d3 = pymupdf.open(T)
assert d3.needs_pass and d3.authenticate("user")
print("SMOKE TEST PASSED")
PY

cp "$WORK/wheelout"/*.whl "$OUT"/
ls -lh "$OUT"
echo "DONE"
