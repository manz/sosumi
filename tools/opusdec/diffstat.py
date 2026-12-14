"""Max abs diff and SNR (dB) of a decode against a reference, both s16le."""
import array
import math
import sys


def main() -> None:
    ref = array.array('h', open(sys.argv[1], 'rb').read())
    out = array.array('h', open(sys.argv[2], 'rb').read())
    n = min(len(ref), len(out))
    sig = sum(x * x for x in ref[:n])
    err = 0
    peak = 0
    for x, y in zip(ref[:n], out[:n]):
        d = x - y
        err += d * d
        peak = max(peak, abs(d))
    snr = math.inf if err == 0 else 10 * math.log10(max(sig, 1) / err)
    extra = '' if len(ref) == len(out) else f' (lengths {len(ref)} vs {len(out)})'
    print(f'{peak:6d} {snr:8.1f}{extra}')


main()
