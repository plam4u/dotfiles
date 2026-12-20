# Swarmholler

From the dotfiles root, run `pm install swarmholler`. Allow about 11 GiB free
for the [starter catalog](https://github.com/emberian/swarmholler#try-it)
plus room for the release index. The installer keeps the metadata, both
databases and downloads in `~/.local/share/swarmholler`, outside dotfiles.
Reinstalling reuses completed databases. Uninstalling removes the command
and keeps the data.

Run `swarmholler --open`, search for a title, and click **Save via BitTorrent**
on a PDF or EPUB result. A mapped release may still be a single TAR archive that Swarmholler cannot extract a book from.

Swarmholler limits results before grep filters them. Search up to 500 records
to find mapped PDF or EPUB editions.

```sh
swarmholler --title 'Pride and Prejudice' --author Austen -n 500 | grep -Ei ' · (pdf|epub) · ' | grep ' · source '
```

Copy the 32-character MD5 and the source number from the same line,
replacing both placeholders below.

```sh
swarmholler --get MD5 --source-id NUMBER --output-dir "$HOME/Downloads"
```

The browser saves to `~/.local/share/swarmholler/downloads`. BitTorrent
peers can see your IP address, and transfers may upload pieces.
