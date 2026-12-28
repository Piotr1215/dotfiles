# yazi

> Terminal file manager. Custom keys come from ~/.config/yazi/keymap.toml, the rest are yazi defaults.
> More information: <https://yazi-rs.github.io/docs/quick-start>.

- Start it (`y` moves the shell to the folder you quit in, `ra` does not; tmux Alt+r, nvim Space -):

`y`

- Quit (`Q` quits without moving the shell):

`q`

- [Custom] Go to ~/dev, ~/Downloads, ~/dev/talks, NAS backup:

`g d | g D | g t | g b`

- [Custom] Flat list of every file below, Esc to leave:

`g f`

- [Custom] Bookmark the item under the cursor, jump to a bookmark:

`m letter | ' letter`

- [Custom] Delete one bookmark, delete all:

`b d | b D`

- [Custom] Open a shell in this folder, exit to return:

`!`

- Parent, down, up, enter folder:

`h | j | k | l`

- Back and forward in history:

`H | L`

- Scroll the preview down, up:

`J | K`

- Open, choose what to open with:

`Enter | O`

- Select one, a range, all:

`Space | v | Ctrl+a`

- Copy, cut, paste:

`y | x | p`

- Trash, delete permanently:

`d | D`

- Create (end with / for a folder), rename (several selected opens a bulk rename):

`a | r`

- Filter this folder, find in it (then n and N):

`f | /`

- Search below by name (fd), by content (rg):

`s | S`

- Jump with fzf, with zoxide:

`z | Z`

- Copy full path, filename:

`c c | c f`

- Sort by modified, size, natural (a capital reverses):

`, m | , s | , n`

- New tab, switch tab:

`t t | 1-9`

- Show running tasks, all keys:

`w | F1`
