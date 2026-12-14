<img src="assets/secfiles.svg" alt="" width="96" align="right">

# SecFiles

Encrypt and decrypt files and folders with a password, from a terminal or
from the Windows Explorer context menu. One static binary, no runtime.

```
$ secfiles report.pdf
     Encrypt report.pdf  (2.4 MiB)
Delete the originals once encrypted? [y/N]
Password:
Confirm:
   Encrypted report.pdf -> report.pdf.sex
             2.4 MiB in 3 ms
```

## Usage

```
secfiles                        interactive mode
secfiles [options] <path>...    encrypt plain files, decrypt .sex files
secfiles encrypt [options] <path>...
secfiles decrypt [options] <path>...
secfiles install                (Windows) add .sex files and the Explorer menu
secfiles uninstall              (Windows) remove them
secfiles config [<setting> [<value>]]
                                show or change the settings

  -d, --delete    delete each source file once it has been processed
  -k, --keep      keep the source files, whatever the settings say
  -f, --force     overwrite existing output files
  -y, --yes       do not ask for confirmation
      --pause     wait for Enter before exiting
  -h, --help      show this help
  -V, --version   show the version
      --          treat every following argument as a path
```

### What happens to a path

| Path                      | Without a command | Result                         |
|---------------------------|-------------------|--------------------------------|
| `notes.txt`               | encrypted         | `notes.txt.sex` next to it     |
| `notes.txt.sex`           | decrypted         | `notes.txt` next to it         |
| folder of plain files     | encrypted         | every file, recursively        |
| folder of `.sex` files    | decrypted         | every `.sex` file, recursively |
| folder holding both       | asks which        | (error when not interactive)   |

`encrypt` / `decrypt` force the direction: `encrypt` skips files that
already end in `.sex`, `decrypt` only touches `.sex` files. Symbolic links
are not followed.

### Interactive mode

Run `secfiles` with no argument, then type a path or drag a file onto the
window (surrounding quotes are removed). An empty line quits.

### Prompts

On a terminal, SecFiles asks before:

- processing a folder (it lists how many files and bytes first);
- deleting the sources, unless `--delete` or `--keep` was given;
- overwriting an existing output, unless `--force` was given.

`--yes` asks none of these: nothing is deleted without `--delete`, and
existing outputs are skipped (reported as such) without `--force`.
Each of these questions can be answered once and for all in the settings.

### Settings

```
$ secfiles config delete always
       Saved delete = always
$ secfiles config
    Settings /home/me/.config/secfiles/config

  delete           always  delete each source file once it has been processed
  overwrite        ask     replace an output file that already exists
  confirm_folders  true    show what a folder holds and ask before processing it
  color            auto    colored output (NO_COLOR still wins)
```

| Setting           | Values                         | Effect                                   |
|-------------------|--------------------------------|------------------------------------------|
| `delete`          | `ask` (default), `always`, `never` | delete the sources after processing  |
| `overwrite`       | `ask` (default), `always`, `never` | replace existing outputs; `never` skips them |
| `confirm_folders` | `true` (default), `false`      | the "Continue?" question for folders     |
| `color`           | `auto` (default), `always`, `never` | colored output                      |

`secfiles config <setting> default` restores a default. Command-line options
win over the settings: `-d` / `-k` over `delete`, `-f` over `overwrite`.
With `delete = always`, SecFiles says so before asking for the password.

The settings are a plain text file, which can also be edited by hand:

| System  | Location                                                         |
|---------|------------------------------------------------------------------|
| Windows | `%APPDATA%\SecFiles\config`                                      |
| Linux   | `$XDG_CONFIG_HOME/secfiles/config`, by default `~/.config/secfiles/config` |
| macOS   | `~/Library/Application Support/SecFiles/config`                  |

`SECFILES_CONFIG` points to another file. A line SecFiles does not
understand is reported and ignored; it never prevents decrypting.

The password is typed without any echo, like `sudo`: nothing is shown, not
even asterisks. When encrypting it is asked twice. When stdin is not a
terminal, the password is read as a single line and nothing is asked, which
allows scripting:

```sh
printf '%s\n' "$PASSWORD" | secfiles -y encrypt backups/
```

### Safety of the outputs

Each output is written to a temporary file in the same folder and only
moved into place once complete and verified. A wrong password or any other
error leaves no partial file behind, and the source is only deleted after
its output is in place.

### Exit status and environment

`0` success, `1` at least one file failed, `2` bad usage.
`NO_COLOR` disables colors, `CLICOLOR_FORCE` forces them, `SECFILES_CONFIG`
selects the settings file.

## Build

Requires [Zig](https://ziglang.org) 0.17.

```sh
zig build -Drelease                            # zig-out/bin/secfiles
zig build -Drelease -Dtarget=x86_64-windows    # zig-out/bin/secfiles.exe
zig build test                                 # unit tests
```

A plain `zig build` produces an unoptimized debug binary, where Argon2id
takes seconds instead of a fraction of one.

## Windows

`secfiles.exe` is its own installer, there is nothing else to ship.
Double-click it: if SecFiles is not installed yet it offers to install
itself, otherwise it opens the interactive mode. From a terminal:

```
secfiles install      copy to %LOCALAPPDATA%\Programs\SecFiles and register
secfiles uninstall    undo everything
```

Installing needs no admin rights and only touches the current user's
registry (`HKEY_CURRENT_USER`):

- the `.sex` file type: double-click decrypts;
- an "Encrypt / decrypt with SecFiles" entry on files and folders;
- an entry in Settings > Apps, from which SecFiles can be uninstalled.

Running `install` again updates the installed copy. Both commands also
remove the entries left by SecFiles 1.x. When SecFiles is launched from
Explorer, its window stays open at the end until Enter is pressed.

## File format

A `.sex` file written by SecFiles 2 is a 64-byte header (magic `SECF`,
version 2, key derivation parameters, salts) followed by the content in
64 KiB chunks.

- **Key**: Argon2id (64 MiB, 3 passes) turns the password into a master
  key, with a random salt shared by all the files of one run so a folder
  costs a single derivation. HKDF-SHA256 with a per-file random salt then
  gives each file its own key.
- **Encryption**: AES-256-GCM on every chunk (STREAM construction). Each
  chunk, their order, the end of the file and the header are authenticated:
  a wrong password, a modified byte, or a truncated or extended file are
  all rejected before the output is kept.

The byte layout is documented at the top of
[`src/container.zig`](src/container.zig).

### Files from SecFiles 1.x

Version 1 (the `sexsec` npm package) used AES-256-CBC with the SHA-256 of
the password as key, and no authentication. SecFiles 2 still decrypts these
files, recognized by the absence of the `SECF` magic, and flags them in its
report. Because that format has no integrity check, a wrong password is only
caught by the padding test: about 1 time in 256 it yields garbage instead of
an error. Encrypting the result again upgrades it to the current format.

SecFiles 1.x cannot read files written by SecFiles 2.
