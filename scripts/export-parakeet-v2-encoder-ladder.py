#!/usr/bin/env python3
"""Combine per-duration Parakeet TDT Encoder .mlpackage models into a multifunction
Encoder.mlmodelc with FluidAudio's encoder-ladder naming contract (Track 1F-2).

FluidAudio (`AsrModels.loadEncoderLadder`) discovers functions named
`enc_<milliseconds>ms` (e.g. `enc_3000ms`, `enc_7000ms`, `enc_15000ms`) on
macOS 15+ and automatically dispatches shorter audio chunks through the
smallest bucket that covers their mel frame count, cutting short-clip ANE
latency without changing model weights or accuracy.

Requirements:
  - Python >= 3.10 with `coremltools >= 8.0`
  - Per-bucket `.mlpackage` encoder exports sharing weights (3s, 7s, 15s)
  - macOS Xcode CLT (`xcrun coremlcompiler`) when `--compile-dir` is passed
"""

from __future__ import annotations

import argparse
import pathlib
import subprocess
import sys


def parse_bucket_spec(spec: str) -> tuple[int, pathlib.Path]:
    if "=" not in spec:
        raise argparse.ArgumentTypeError(
            f"Expected <milliseconds>=<path/to/Encoder.mlpackage>, got {spec!r}"
        )
    ms_str, path_str = spec.split("=", 1)
    try:
        ms = int(ms_str)
    except ValueError as exc:
        raise argparse.ArgumentTypeError(f"Invalid millisecond duration {ms_str!r}") from exc
    if ms <= 0:
        raise argparse.ArgumentTypeError(f"Duration must be positive milliseconds, got {ms}")
    path = pathlib.Path(path_str).expanduser().resolve()
    if not path.exists():
        raise argparse.ArgumentTypeError(f"Bucket .mlpackage not found: {path}")
    return ms, path


def build_multifunction_package(
    buckets: list[tuple[int, pathlib.Path]],
    default_ms: int,
    output_mlpackage: pathlib.Path,
) -> pathlib.Path:
    try:
        import coremltools as ct
    except ImportError as exc:
        raise SystemExit(
            "coremltools >= 8.0 is required to assemble multifunction CoreML packages "
            "(install with `pip install 'coremltools>=8.0'`)."
        ) from exc

    desc = ct.utils.MultiFunctionDescriptor()
    sorted_buckets = sorted(buckets, key=lambda item: item[0])
    function_names: list[str] = []

    for ms, pkg_path in sorted_buckets:
        fn_name = f"enc_{ms}ms"
        desc.add_function(str(pkg_path), src_function_name="main", target_function_name=fn_name)
        function_names.append(fn_name)

    default_fn = f"enc_{default_ms}ms"
    if default_fn not in function_names:
        default_fn = function_names[-1]
    desc.default_function_name = default_fn

    output_mlpackage = output_mlpackage.expanduser().resolve()
    output_mlpackage.parent.mkdir(parents=True, exist_ok=True)
    ct.utils.save_multifunction(desc, str(output_mlpackage))
    print(f"Saved multifunction encoder package: {output_mlpackage} (functions={function_names}, default={default_fn})")
    return output_mlpackage


def compile_mlmodelc(mlpackage_path: pathlib.Path, output_dir: pathlib.Path) -> pathlib.Path:
    output_dir = output_dir.expanduser().resolve()
    output_dir.mkdir(parents=True, exist_ok=True)
    cmd = ["xcrun", "coremlcompiler", "compile", str(mlpackage_path), str(output_dir)]
    subprocess.run(cmd, check=True)
    compiled = output_dir / (mlpackage_path.stem + ".mlmodelc")
    print(f"Compiled multifunction encoder bundle: {compiled}")
    return compiled


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Assemble a multifunction Parakeet TDT Encoder ladder for FluidAudio."
    )
    parser.add_argument(
        "--bucket",
        action="append",
        required=True,
        type=parse_bucket_spec,
        help="Bucket mapping <milliseconds>=<path/to/Encoder.mlpackage> (repeatable, e.g. 3000=enc3s.mlpackage).",
    )
    parser.add_argument(
        "--default-ms",
        type=int,
        default=15000,
        help="Default encoder function duration in ms (default: 15000).",
    )
    parser.add_argument(
        "--output-package",
        type=pathlib.Path,
        required=True,
        help="Output path for assembled Encoder.mlpackage.",
    )
    parser.add_argument(
        "--compile-dir",
        type=pathlib.Path,
        default=None,
        help="Optional output directory to run `xcrun coremlcompiler compile` into Encoder.mlmodelc.",
    )
    args = parser.parse_args(argv)

    pkg = build_multifunction_package(args.bucket, args.default_ms, args.output_package)
    if args.compile_dir is not None:
        compile_mlmodelc(pkg, args.compile_dir)
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
