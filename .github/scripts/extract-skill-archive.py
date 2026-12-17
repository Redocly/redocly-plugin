# Extracts a skill archive into an empty folder: python3 -I extract-skill-archive.py <archive> <folder>
# It checks every entry before it writes a file, and refuses the whole archive on the first bad entry.
import sys
import tarfile
from pathlib import Path, PurePosixPath

MAX_FILES = 100
MAX_BYTES = 2 * 1024 * 1024
EXTENSIONS = ('.md', '.png', '.jpg', '.jpeg', '.gif', '.webp')


class RefusedArchive(Exception):
    pass


def check_path(path):
    if path.startswith('/'):
        raise RefusedArchive(f'The entry {path!r} has an absolute path.')
    if '\\' in path:
        raise RefusedArchive(f'The entry {path!r} has a backslash.')
    if any(ord(character) < 32 or ord(character) == 127 for character in path):
        raise RefusedArchive(f'The entry {path!r} has a control character.')
    for segment in path.split('/'):
        if segment == '':
            raise RefusedArchive(f'The entry {path!r} has an empty segment.')
        if segment == '..':
            raise RefusedArchive(f"The entry {path!r} has a '..' segment.")
        if segment.startswith('.'):
            raise RefusedArchive(f'The entry {path!r} has a hidden segment.')
    if not path.lower().endswith(EXTENSIONS):
        raise RefusedArchive(f'The entry {path!r} has an extension that is not .md, .png, .jpg, .jpeg, .gif or .webp.')


def read_files(archive):
    files = {}
    total_bytes = 0
    try:
        with tarfile.open(archive, 'r:gz') as tar:
            for member in tar:
                if not member.isreg():
                    raise RefusedArchive(f'The entry {member.name!r} is not a regular file.')
                check_path(member.name)
                if member.name in files:
                    raise RefusedArchive(f'The entry {member.name!r} is in the archive more than once.')
                if len(files) == MAX_FILES:
                    raise RefusedArchive(f'The archive has more than {MAX_FILES} files.')
                total_bytes += member.size
                if total_bytes > MAX_BYTES:
                    raise RefusedArchive('The files in the archive are larger than 2 MiB.')
                files[member.name] = tar.extractfile(member).read()
    except (tarfile.TarError, OSError, EOFError):
        raise RefusedArchive('The archive is not a valid .tar.gz file.')
    if 'SKILL.md' not in files:
        raise RefusedArchive('The archive has no SKILL.md at its root.')
    folders = {str(parent) for path in files for parent in PurePosixPath(path).parents}
    conflicts = sorted(folders.intersection(files))
    if conflicts:
        raise RefusedArchive(f'The entry {conflicts[0]!r} is a file and a folder.')
    return files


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
