# lpw

Store and read passwords in the macOS keychain, enforced with Touch ID.

```
lpw add <item name>                  Prompt for a password and store it
lpw read [-s sep] <item name>...     Print the stored passwords
lpw view <item name>                 Show the item's details
lpw del <item name>                  Delete the stored password
lpw list                             List the stored item names
lpw export                           Write every password to stdout, for backup
lpw import [-f]                      Read an export from stdin, -f replaces existing items
lpw version                          Print the version, also as `lpw --version`
```

Exit codes: 0 ok, 1 error, 2 no such item, 3 cancelled, 64 usage.

`lpw read` writes the stored bytes to stdout and adds a newline only when stdout
is a terminal, so `lpw read db > secret` and `PASS="$(lpw read db)"` both give
you exactly what was stored, but `lpw read db` will append a newline so that
it's easier to use in the terminal.

### Reading several passwords at once

Given several names, `lpw read` asks for Touch ID once and prints the passwords
in the order given, separated by a NUL byte. There is no separator after the
last one. If any name does not exist, it fails with exit code 2 before asking
for Touch ID, and prints nothing.

```sh
{ IFS= read -r -d '' DB_PASS; IFS= read -r -d '' API_KEY; } < <(lpw read db api)
```

Use `-s` to choose another separator, such as `lpw read -s , db api`. If one of
the passwords contains the separator, `lpw read` fails with exit code 64 and
prints nothing, so the output can always be split back apart. Put `--` before
a name that starts with a dash.

Items are generic passwords in the data protection keychain, keyed on the item
name as the service and your short user name as the account. Each one carries a
`.userPresence` access control, so macOS asks for Touch ID, or your login
password where Touch ID is unavailable, before it releases the password to any
process. A process that has not authenticated cannot read the item at all, not
even by shelling out to `/usr/bin/security`.

## Bash completion

`completions/lpw.bash` completes the subcommands, and completes item names for
`read`, `view` and `del` by calling `lpw list`. That reads the name index, so it
does not ask for Touch ID. Names are not offered for `add`, where the name is
usually a new one.

`make install` copies the file to
`$XDG_DATA_HOME/bash-completion/completions/lpw`, defaulting to
`~/.local/share`. Install it on its own with `make install-completion`, or
somewhere else with `make install-completion COMPLETION_DIR=...`.

bash-completion 2 reads that directory on demand, so there is nothing more to
do. Version 1, which is what Homebrew's `bash-completion` formula still is,
does not know about it and needs a loop in `~/.bashrc`:

```sh
if [ -z "$BASH_COMPLETION_VERSINFO" ]; then
    for completion in "${XDG_DATA_HOME:-$HOME/.local/share}/bash-completion/completions"/*; do
        [ -f "$completion" ] && source "$completion"
    done
fi
```

`BASH_COMPLETION_VERSINFO` is set by version 2 and not by version 1, so that
loop does nothing once you move to `bash-completion@2`. Without
bash-completion at all, source `completions/lpw.bash` from `~/.bashrc`
directly.

## Backup

Keychain items cannot be copied off this Mac. They are bound to the Secure
Enclave and stored `WhenUnlockedThisDeviceOnly`, so a Time Machine copy of the
keychain file doesn't restore them on other hardware. They are not in iCloud
Keychain either.

As such, export and import commands are available. `export` generates a JSON
file with every password in plain text, so send it straight into something
encrypted:

```sh
brew install age                   # once, age is not part of macOS

lpw export | age -p > lpw.age      # back up, asks for a passphrase
age -d lpw.age | lpw import        # restore using the same passphrase
```

Note that as we're using pipe both programs are started at once, so `age` asks
for the passphrase while `lpw` is still waiting for Touch ID. Answer the Touch
ID prompt first, then type the passphrase. `age -p` reads the passphrase from
the terminal rather than from stdin, so you can enter the passphrase to encrypt
the export that is piped into it.

The format is JSON, with each password base64 encoded.

`lpw import` reads that JSON from stdin. It stores each item under the account
of whoever runs it, so an export can be used to move the item list between
users and computers.

Items that already exist are skipped unless `-f` is passed to replace them.


## Development of lpw

### One-time setup in order to build it

The profile can be either a Developer ID profile from the developer portal or a
development profile minted by Xcode. Both work. A Developer ID profile is the
better one as it is not tied to this Mac's registration, and renewing it
does not involve Xcode. On the flip side, a development profile is quicker to
get if you have Xcode open anyway.

`make` reads the profile and picks the matching signing identity, so there is
nothing to set by hand. `make profile-info` says which one it will use.

#### Developer ID profile from Apple's developer portal

1. Run `security find-identity -v -p codesigning`. The 10-character code in
   parentheses after your Developer ID Application identity is your team
   identifier.
2. In the developer portal, under Certificates, Identifiers & Profiles, go to
   Identifiers, click +, choose App IDs, then App, and register an explicit
   bundle identifier (e.g. `com.19ft.lpw`). No capabilities need enabling, as
   `keychain-access-groups` is granted implicitly for groups prefixed with your
   own team identifier.
3. Go to Profiles, click +, choose Developer ID under Distribution, select that
   App ID and your Developer ID Application certificate, and download it.
4. Run `make fetch-profile PROFILE_SRC=~/Downloads/lpw.provisionprofile`.

If the portal will not offer you a Developer ID profile for the App ID, add a
capability that does require a profile. App Groups is the usual choice, and it
makes the option appear.

#### Development profile from Xcode

1. Open Xcode and choose File > New > Project > macOS > App.
2. Set the product name to `lpw`, the bundle identifier (e.g. `com.19ft.lpw`),
   and the team to the one you want the keychain items to belong to.
3. On the Signing & Capabilities tab, make sure Automatically manage signing is
   ticked, then click + Capability and add Keychain Sharing. Add the bundle
   id group (`com.19ft.lpw` or whatever).
4. Build the throwaway project once with Cmd-B. Xcode registers this Mac and
   writes a profile into
   `~/Library/Developer/Xcode/UserData/Provisioning Profiles/`. It normally
   issues a team wildcard, "Mac Team Provisioning Profile: *", which grants
   `TEAM.*` keychain groups and so covers this tool. `make fetch-profile`
   accepts either that or a profile naming the bundle identifier exactly.
5. Delete the throwaway project. The profile stays.
6. Run `make fetch-profile`. It prefers a Developer ID profile for this bundle
   identifier, then an exact development match, then the team wildcard.

Once done, you do not need to keep the Xcode project.

#### Build and install

```sh
make                 # builds and signs build/lpw.app
make install         # copies to ~/Applications, links ~/bin/lpw, installs
                     # the bash completion
```

### Rebuilding later

While the profile is current, `make` is self-contained and signs from
`profile/lpw.provisionprofile`. That directory is gitignored, so a fresh clone
needs `make fetch-profile` first. `make profile-info` prints what the current
profile grants, when it expires, and which identity it will be signed with.

An expired profile stops the binary launching, with AMFI error `-413` visible in
`log show`. A Developer ID profile is renewed by downloading a fresh one from
the portal and running `make fetch-profile PROFILE_SRC=...` again. An Xcode
team wildcard is managed team-wide, so building any project on the same team
refreshes it and a plain `make fetch-profile` will pick it up.

Developer ID signing is timestamped, which needs network access. Build offline
with `make TIMESTAMP=`.

`make` picks the certificate from the profile, signing a Developer ID profile
with Developer ID Application and a development profile with Apple Development.
Set `IDENTITY` when the short name matches more than one certificate, such as
when you hold an Apple Development certificate for two teams. Set it to the
full common name or a SHA-1 from `security find-identity -v -p codesigning`:

```sh
make IDENTITY="Apple Development: Your Name (TEAMID)"
```

Switching between the two kinds of profile keeps your stored passwords. Access
is keyed on the team identifier and bundle identifier, so any certificate from
the same team reaches the same items.

### Pick your own bundle identifier

`com.19ft.lpw` is my bundle identifier and can only be signed by me, so anyone
else building this has to choose their own. Edit `BUNDLE_ID` at the top of the
Makefile once, rather than passing `make BUNDLE_ID=com.example.lpw` on every
invocation, and register that identifier as the App ID in the steps above.

### Do not change it afterwards

Stored passwords are bound to the keychain access group `TEAM.BUNDLE_ID`. A
binary built under a different bundle identifier or a different team cannot
read anything stored by this one, and the only way across is to read each
password out with the old binary and add it again with the new one.

Profile and certificate expiry do not have this effect. They stop the binary
launching, and re-signing restores access to everything that was already
stored.

Passwords are bound to this Mac's Secure Enclave, so they do not sync to your
other machines even with the same tool installed there. Moving them anywhere
means `lpw export` and `lpw import`, described above.

### The name index

Reading the attributes of a Touch ID protected item is slow, whether it is
fetched on its own or as part of a bulk query. Therefore, `lpw` keeps the names
in one plain item instead, stored under the reserved service name `.lpw-index`,
and `add` and `del` update it. `lpw list` is much quicker.

If the index goes missing, `lpw list` falls back to enumerating the keychain
and writes the index back. An index that is present but stale does not fix
itself, so `add` and `del` report a warning if they cannot update it. Deleting
the `.lpw-index` item forces a clean rebuild.

## Notes

* Passwords are read from the terminal with echo turned off and are never
  passed as command arguments, so they stay out of `ps` output and shell
  history.
* With stdin redirected, `lpw add` takes all of it as the password, minus one
  trailing line ending, and skips the retype.
* The version number is in `src/main.swift`. The Makefile reads it back out of
  the `let version` line to fill in the bundle's `CFBundleShortVersionString`.
* `lpw add` asks before replacing an item that already exists, and `lpw del`
  asks before deleting, whenever it is talking to a terminal. Both skip the
  question when stdin is redirected.
* `make install` puts the bundle in `~/Applications` and links `~/bin/lpw` to
  the executable inside it. Override `PREFIX` and `LINK_DIR` to change either,
  and `COMPLETION_DIR` for where the bash completion goes.
