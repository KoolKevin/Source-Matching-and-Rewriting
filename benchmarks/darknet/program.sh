#!/usr/bin/env bash
# YOLOv3 object detection with darknet, on its sample image. The time is the
# one darknet prints for the detection, without loading the weights. The
# check is the list of objects found, with their confidence. See
# ../measure.py for the protocol.
set -euo pipefail

COMMIT=f6afaabcdf85f77e7aff2ec55c020c0e297c77f9
WEIGHTS=https://data.pjreddie.com/files/yolov3.weights
cache=$2

case "$1" in
  prepare)
    if [ ! -d "$cache/src" ]; then
      git clone -q https://github.com/pjreddie/darknet.git "$cache/src.tmp"
      git -C "$cache/src.tmp" checkout -q "$COMMIT"
      mv "$cache/src.tmp" "$cache/src"
    fi
    if [ ! -s "$cache/yolov3.weights" ]; then
      wget -q -O "$cache/yolov3.weights.tmp" "$WEIGHTS"
      mv "$cache/yolov3.weights.tmp" "$cache/yolov3.weights"
    fi
    ;;
  build)
    out=$3
    # The sources without .git: its read only packs cannot be copied on a
    # volume mounted from macOS, and the build does not need them.
    tar -C "$cache/src" --exclude=.git -cf - . | tar -C "$out" -xf -
    cd "$out"
    build_cc="$CC"
    if [ -n "${SMR_CC_ALL-}" ]; then
      # Bypass CIR miscompilation in src/image.c (stb_image.h "invalid PLTE")
      # under SMR_CC_ALL=1 and log it as FALLBACK so measure.py reports it.
      build_cc="$PWD/smr-cc-wrapper.sh"
      cat > "$build_cc" <<'WRAPPER'
#!/usr/bin/env bash
set -u
real_cc="${REAL_SMR_CC:?}"
std_clang="${SMR_CC_CLANG:-clang}"

orig=("$@")
compile=0
source=""
while [ $# -gt 0 ]; do
  case "$1" in
    -c) compile=1 ;;
    -o|-I|-D|-U|-include|-isystem|-idirafter|-MF|-MT|-MQ)
      [ $# -gt 1 ] && shift
      ;;
    *.c) [ -n "$source" ] && source=MANY || source=$1 ;;
  esac
  shift
done

if [ "$compile" = 1 ]; then
  case "$source" in
    image.c|*/image.c)
      echo "FALLBACK $source (invalid PLTE in stb_image.h under CIR)" >> "${SMR_CC_LOG:-/dev/null}"
      exec "$std_clang" "${orig[@]}"
      ;;
  esac
fi

exec "$real_cc" "${orig[@]}"
WRAPPER
      chmod +x "$build_cc"
    fi
    # OpenBLAS is linked in every configuration, used by blas.pat only.
    REAL_SMR_CC="$CC" make -j"$(nproc)" CC="$build_cc" OPTS="${OPT:--O3} -ffast-math" \
      LDFLAGS="-lm -pthread -lopenblas" >build.log 2>&1 ||
      { tail -30 build.log >&2; exit 1; }
    ;;
  run)
    out=$3
    cd "$out"
    # One thread, like the code it replaces.
    OPENBLAS_NUM_THREADS=1 ./darknet detect cfg/yolov3.cfg \
      "$cache/yolov3.weights" data/dog.jpg \
      >run.log 2>&1 || { tail -30 run.log >&2; exit 1; }
    sed -n 's/.*Predicted in \([0-9.]*\) seconds.*/time=\1/p' run.log
    # The objects, one "label: confidence" per line, in a stable order, or
    # none when darknet found nothing (it does not fail when it cannot read
    # its inputs).
    objects=$(grep -E '^[a-z ]+: [0-9]+%$' run.log | sort | tr ' \n' '_;' || true)
    echo "check_objects=${objects:-none}"
    ;;
esac