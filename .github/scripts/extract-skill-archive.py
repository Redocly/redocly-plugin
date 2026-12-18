# Extracts a skill archive into an empty folder: python3 -I extract-skill-archive.py <archive> <folder>
# It checks every entry before it writes a file, and refuses the whole archive on the first bad entry.
import io
import sys
import tarfile
import zlib
from pathlib import Path, PurePosixPath

MAX_FILES = 100
MAX_BYTES = 2 * 1024 * 1024
# Each tar member adds a 512-byte header and up to 511 bytes of padding. The end adds two blocks and pads to a 10240-byte record.
MAX_TAR_BYTES = MAX_BYTES + MAX_FILES * 1024 + 1024 + 10240
MAX_PATH_BYTES = 100
EXTENSIONS = ('.md', '.png', '.jpg', '.jpeg', '.gif', '.webp')
# The offsets of mode, uid, gid, size, mtime, chksum, devmajor and devminor in a ustar header.
NUMBER_FIELDS = (100, 108, 116, 124, 136, 148, 329, 337)
POSIX_MAGIC = b'ustar\x0000'


class RefusedArchive(Exception):
    pass


def decompress(archive):
    decompressor = zlib.decompressobj(wbits=31)
    try:
        tar_bytes = decompressor.decompress(Path(archive).read_bytes(), MAX_TAR_BYTES + 1)
    except zlib.error:
        raise RefusedArchive('The archive is not a valid .tar.gz file.')
    if len(tar_bytes) > MAX_TAR_BYTES:
        raise RefusedArchive(f'The archive unpacks to more than {MAX_TAR_BYTES} bytes.')
    if not decompressor.eof or decompressor.unused_data:
        raise RefusedArchive('The archive is not a valid .tar.gz file.')
    return tar_bytes


def check_header(tar, member, header):
    name = ascii(member.name)
    if tar.pax_headers or member.pax_headers or member.offset_data != member.offset + tarfile.BLOCKSIZE:
        raise RefusedArchive(f'The entry {name} has a PAX or GNU extension header.')
    if header[257:265] != POSIX_MAGIC:
        raise RefusedArchive(f'The entry {name} does not have a POSIX ustar header.')
    if any(header[offset] & 0x80 for offset in NUMBER_FIELDS):
        raise RefusedArchive(f'The entry {name} has a base-256 number.')


def check_path(path):
    name = ascii(path)
    if not path.isprintable():
        raise RefusedArchive(f'The entry {name} has a character that is not printable.')
    if len(path.encode()) > MAX_PATH_BYTES:
        raise RefusedArchive(f'The entry {name} is longer than {MAX_PATH_BYTES} bytes.')
    if path.startswith('/'):
        raise RefusedArchive(f'The entry {name} has an absolute path.')
    if '\\' in path:
        raise RefusedArchive(f'The entry {name} has a backslash.')
    if '`' in path:
        raise RefusedArchive(f'The entry {name} has a backtick.')
    for segment in path.split('/'):
        if segment == '':
            raise RefusedArchive(f'The entry {name} has an empty segment.')
        if segment == '..':
            raise RefusedArchive(f"The entry {name} has a '..' segment.")
        if segment.startswith('.'):
            raise RefusedArchive(f'The entry {name} has a hidden segment.')
    if not path.lower().endswith(EXTENSIONS):
        raise RefusedArchive(f'The entry {name} has an extension that is not .md, .png, .jpg, .jpeg, .gif or .webp.')


def read_files(archive):
    tar_bytes = decompress(archive)
    files = {}
    total_bytes = 0
    try:
        with tarfile.open(fileobj=io.BytesIO(tar_bytes), mode='r:', encoding='utf-8') as tar:
            for member in tar:
                if not member.isreg():
                    raise RefusedArchive(f'The entry {ascii(member.name)} is not a regular file.')
                check_header(tar, member, tar_bytes[member.offset:member.offset + tarfile.BLOCKSIZE])
                check_path(member.name)
                if member.name in files:
                    raise RefusedArchive(f'The entry {ascii(member.name)} is in the archive more than once.')
                if len(files) == MAX_FILES:
                    raise RefusedArchive(f'The archive has more than {MAX_FILES} files.')
                total_bytes += member.size
                if total_bytes > MAX_BYTES:
                    raise RefusedArchive('The files in the archive are larger than 2 MiB.')
                files[member.name] = tar.extractfile(member).read()
    except (tarfile.TarError, ValueError, EOFError):
        raise RefusedArchive('The archive is not a valid .tar.gz file.')
    if 'SKILL.md' not in files:
        raise RefusedArchive('The archive has no SKILL.md at its root.')
    folders = {str(parent) for path in files for parent in PurePosixPath(path).parents}
    conflicts = sorted(folders.intersection(files))
    if conflicts:
        raise RefusedArchive(f'The entry {ascii(conflicts[0])} is a file and a folder.')
    check_case(sorted(files) + sorted(folders))
    return files


def check_case(paths):
    paths_by_lower_case = {}
    for path in paths:
        other = paths_by_lower_case.setdefault(path.lower(), path)
        if other != path:
            raise RefusedArchive(f'The entries {ascii(other)} and {ascii(path)} differ only by case.')


def write_files(files, folder):
    for path, data in files.items():
        target = Path(folder, path)
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(data)
        target.chmod(0o644)


def main():
    archive, folder = sys.argv[1:]
    try:
        files = read_files(archive)
    except RefusedArchive as error:
        sys.exit(str(error))
    write_files(files, folder)


main()
