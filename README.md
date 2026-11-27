# gridwin.el

Balanced grid and master window layouts for Emacs, tiling-window-manager style.

Instead of stacking N narrow windows side by side, `gridwin` rearranges all windows of a frame using both horizontal and vertical space.

## Layouts

| Layout   | Description |
|----------|-------------|
| `grid`   | Balanced grid. Tries every rows × columns combination (with rows/columns of different sizes when N does not make a perfect grid) and picks the one whose cells are closest to `gridwin-aspect-ratio`. 8 windows on a 16:9 monitor become 2 rows × 4 columns. |
| `bsp`    | Recursive binary partition: cuts the rectangle in half along its longer side, then cuts each half, and so on. Each part gets an area proportional to the number of windows it will hold. |
| `master` | One large main window in the top-left corner and the others in an "L" along the right edge and the bottom edge. |

The windows form a ring. In the `master` layout the order is: the main window, then the right column from top to bottom, then the bottom strip from right to left. `gridwin-cycle` rotates the buffers along this ring, so the next buffer goes to the main window (like the `rotate` of a tiling WM).

Side windows (`display-buffer-in-side-window`) stay where they are; only the main area of the frame is rearranged.

## Installation

Requires Emacs 27.1 or later.

Clone the repository and add it to `load-path`:

```elisp
(add-to-list 'load-path "~/repos/gridwin.el")
(require 'gridwin)
(keymap-global-set "C-c w" gridwin-command-map) ; Emacs 29+
;; or: (global-set-key (kbd "C-c w") gridwin-command-map)
(repeat-mode 1) ; optional: C-c w n n n ... to cycle
```

## Commands

| Command                    | Action |
|----------------------------|--------|
| `gridwin-arrange`          | Balanced grid (`C-u` asks for the frame) |
| `gridwin-master`           | Master layout (`C-u` asks for the frame) |
| `gridwin-toggle-layout`    | Switch between the two |
| `gridwin-cycle`            | Next buffer goes to the main window |
| `gridwin-cycle-backward`   | Same, in the opposite direction |
| `gridwin-promote`          | Swap the selected window with the main one |
| `gridwin-focus-next`       | Move focus along the ring, leaving buffers alone |
| `gridwin-focus-previous`   | Same, in the opposite direction |
| `gridwin-master-grow`      | Grow the main window |
| `gridwin-master-shrink`    | Shrink the main window |
| `gridwin-new-window`       | Add a window and redo the layout |
| `gridwin-delete-window`    | Remove the selected window and redo the layout |

## Keys

`gridwin-command-map` is a prefix map (for example bound to `C-c w`):

| Key   | Command |
|-------|---------|
| `g`   | `gridwin-arrange` |
| `m`   | `gridwin-master` |
| `SPC` | `gridwin-toggle-layout` |
| `c`   | `gridwin-new-window` |
| `x`   | `gridwin-delete-window` |
| `n` / `p` | `gridwin-cycle` / `gridwin-cycle-backward` |
| `j` / `k` | `gridwin-focus-next` / `gridwin-focus-previous` |
| `RET` | `gridwin-promote` |
| `l` / `h` | `gridwin-master-grow` / `gridwin-master-shrink` |

With `repeat-mode`, the keys `n p j k RET l h` (`gridwin-repeat-map`) keep working after a command, without the prefix.

## Customization

`M-x customize-group RET gridwin`

| Variable                      | Default | Description |
|-------------------------------|---------|-------------|
| `gridwin-aspect-ratio`        | `1.0`   | Ideal aspect ratio (width / height) of each window, in visual units. Larger values, such as `1.6`, favor wider windows. |
| `gridwin-uniformity-weight`   | `1.0`   | Weight given to windows of similar sizes. `0` considers only each window's aspect ratio; larger values prefer regular grids. |
| `gridwin-balanced-layout`     | `grid`  | Algorithm used by `gridwin-arrange`: `grid` or `bsp`. |
| `gridwin-master-fraction`     | `0.6`   | Fraction of the frame width and height taken by the main window. |
| `gridwin-master-step`         | `0.05`  | How much `gridwin-master-grow` and `gridwin-master-shrink` change the fraction. |
| `gridwin-tty-char-ratio`      | `2.0`   | Approximate height / width of a character cell on terminal frames. |
