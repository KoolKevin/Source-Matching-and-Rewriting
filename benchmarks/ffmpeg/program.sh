#!/usr/bin/env bash
# The arnndn filter of FFmpeg (RNNoise noise suppression) on five minutes of a
# tone mixed with pink noise, generated with a fixed seed. FFmpeg is built
# without assembly, so the C loops the patterns target are the ones that run.
# The time is the real time FFmpeg reports for the whole command. The checks
# are the number of samples, the sum of magnitudes and the energy of the
# denoised audio. See
# ../measure.py for the protocol.
set -euo pipefail

TAG=n8.0.3
MODELS=0fda24c46d78f0207d820bb970fbe85c1971b39c
cache=$2

case "$1" in
  prepare)
    if [ ! -s "$cache/std.rnnn" ]; then
      wget -q -O "$cache/std.rnnn.tmp" \
        "https://raw.githubusercontent.com/richardpl/arnndn-models/$MODELS/std.rnnn"
      mv "$cache/std.rnnn.tmp" "$cache/std.rnnn"
    fi
    if [ ! -d "$cache/src" ]; then
      git clone -q --depth 1 --branch "$TAG" https://github.com/FFmpeg/FFmpeg.git \
        "$cache/src.tmp"
      mv "$cache/src.tmp" "$cache/src"
    fi
    # Configured once, with clang, so that every configuration builds the
    # same features. Configured again when these options change.
    options=(--cc=clang --disable-everything --disable-asm
      --disable-doc --disable-debug --disable-autodetect
      --enable-ffmpeg --disable-ffprobe --disable-ffplay
      --enable-protocol=file,pipe --enable-indev=lavfi
      --enable-filter=arnndn,sine,anoisesrc,amix,aresample,aformat,anull,abuffer,abuffersink
      --enable-decoder=pcm_s16le,pcm_f64le
      --enable-encoder=pcm_f32le --enable-muxer=pcm_f32le)
    if [ "$(cat "$cache/configured-with" 2>/dev/null)" != "${options[*]}" ]; then
      cd "$cache/src"
      ./configure "${options[@]}" >configure.log 2>&1 ||
        { tail -30 configure.log >&2; exit 1; }
      echo "${options[*]}" > "$cache/configured-with"
    fi
    ;;
  build)
    out=$3
    # The sources without .git: its read only packs cannot be copied on a
    # volume mounted from macOS, and the build does not need them.
    tar -C "$cache/src" --exclude=.git -cf - . | tar -C "$out" -xf -
    cd "$out"
    # The level of the configuration instead of the -O3 of configure.
    sed -i "s/ -O3 / ${OPT:--O3} /" ffbuild/config.mak
    build_cc="$CC"
    if [ -n "${SMR_CC_ALL-}" ]; then
      # Bypass the miscompiled break in ff_tx_fft_factor_init_float_c under
      # SMR_CC_ALL=1 and log it as FALLBACK so measure.py reports it.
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
    *libavutil/tx_float.c)
      echo "FALLBACK libavutil/tx_float.c (miscompiled break in ff_tx_fft_factor_init_float_c)" >> "${SMR_CC_LOG:-/dev/null}"
      exec "$std_clang" "${orig[@]}"
      ;;
  esac
fi

exec "$real_cc" "${orig[@]}"
WRAPPER
      chmod +x "$build_cc"
    fi
    REAL_SMR_CC="$CC" make -j"$(nproc)" CC="$build_cc" ffmpeg >build.log 2>&1 ||
      { tail -30 build.log >&2; exit 1; }
    ;;
  run)
    out=$3
    cd "$out"
    ./ffmpeg -nostdin -hide_banner -benchmark -y \
      -f lavfi -i "sine=frequency=440:sample_rate=48000:duration=300" \
      -f lavfi -i "anoisesrc=color=pink:sample_rate=48000:duration=300:seed=42" \
      -filter_complex "[0][1]amix=inputs=2,arnndn=m=$cache/std.rnnn" \
      -f f32le denoised.raw >run.log 2>&1 || { tail -30 run.log >&2; exit 1; }
    sed -n 's/.*rtime=\([0-9.]*\)s.*/time=\1/p' run.log
    python3 - <<'PY'
import array
samples = array.array("f")
with open("denoised.raw", "rb") as f:
    samples.frombytes(f.read())
print(f"check_samples={len(samples)}")
print(f"check_magnitude={sum(abs(x) for x in samples):.10g}")
print(f"check_energy={sum(x * x for x in samples):.10g}")
PY
    ;;
esac