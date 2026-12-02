import argparse
from concurrent.futures import ThreadPoolExecutor
import hashlib
from pathlib import Path
import subprocess
import tarfile
from tempfile import TemporaryDirectory


RLOTTIE_SHA256 = "030ccbc270f144b4f3519fb3b86e20dd79fb48d5d55e57f950f12bab9b65216a"
TARGET = ["-target", "aarch64-linux-musl", "-mcpu=baseline"]


def build(archive, zlib, output, zig, jobs):
    if hashlib.sha256(archive.read_bytes()).hexdigest() != RLOTTIE_SHA256:
        raise ValueError("Expected the pinned Samsung rlottie v0.2 source archive.")
    helper = Path(__file__).with_name("render-tgs.cpp")
    with TemporaryDirectory(prefix="spgram-tgs-", dir=output.parent) as directory:
        work = Path(directory)
        with tarfile.open(archive) as source:
            source.extractall(work, filter="data")
        root = work / "rlottie-0.2"
        (work / "config.h").write_text("\n", encoding="ascii")
        units = [root / "src" / folder for folder in ("binding/c", "lottie", "vector", "vector/freetype")]
        includes = units + [root / "inc", root / "src/vector/pixman", work, zlib / "include"]
        sources = sorted(path for folder in units for path in folder.glob("*.cpp")) + [helper]
        flags = TARGET + ["-std=c++14", "-O2", "-fno-exceptions", "-fno-rtti"]
        flags += [f"-I{folder}" for folder in includes]

        def compile_source(path):
            obj = work / (path.stem + ".o")
            subprocess.run([zig, "c++", *flags, "-c", path, "-o", obj], check=True)
            return obj

        with ThreadPoolExecutor(jobs) as pool:
            objects = list(pool.map(compile_source, sources))
        subprocess.run([zig, "c++", *TARGET, "-static", "-s", *objects, zlib / "lib/libz.a",
                        "-o", output], check=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("archive", type=Path)
    parser.add_argument("zlib", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--zig", default="zig")
    parser.add_argument("--jobs", default=4, type=int)
    args = parser.parse_args()
    args.output.parent.mkdir(parents=True, exist_ok=True)
    build(args.archive.resolve(), args.zlib.resolve(), args.output.resolve(), args.zig, args.jobs)
