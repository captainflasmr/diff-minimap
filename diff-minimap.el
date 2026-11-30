;;; diff-minimap.el --- VSCode-style minimap showing diff regions -*- lexical-binding: t; -*-
;;
;; Author: James Dyer <captainflasmr@gmail.com>
;; Version: 0.13.0
;; Package-Requires: ((emacs "27.1"))
;; Keywords: vc, tools, convenience
;; URL: https://github.com/captainflasmr/diff-minimap
;;
;; This file is not part of GNU Emacs.
;;
;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or (at
;; your option) any later version.
;;
;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.
;;
;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.
;;
;;; Commentary:
;;
;; diff-minimap renders a tiny side-window minimap that colour-codes every
;; line according to its diff status (added / changed / removed) while
;; also marking the visible viewport and current cursor row.
;;
;; Quick start:
;;
;;   (require 'diff-minimap)
;;   M-x diff-minimap-toggle      ;; open/close the minimap
;;   F7 / Shift-F7                ;; step through diff hunks
;;   C-c r                        ;; revert the hunk at point inline
;;   C-c d                        ;; dispatch menu (needs transient)
;;
;; The toggle is deliberately left unbound so loading the package does not
;; shadow stock VC keys (`C-x v m' is `vc-merge').  Bind it in your own
;; configuration if you want a shortcut.  `diff-minimap-mode' is
;; buffer-local: enable it separately in each file where you want the
;; minimap.  By default opening the minimap only marks changed lines
;; with fringe bars.  Set `diff-minimap-inline-preview' to non-nil to
;; also show every hunk inline; removed lines then become read-only
;; virtual text, while added/changed lines stay in the buffer and can
;; be edited in place.  Changed lines are refined at word level like
;; `vc-diff'.  The diff updates live as you type, and reverting text
;; to HEAD removes the inline hunk.  Hunk navigation also unfolds
;; hidden content (Org subtrees, outline entries, hideshow blocks) at
;; the destination.  `C-c r' restores the hunk at point to its HEAD
;; text without saving.
;; The minimap auto-refreshes on scroll and save.  Click a
;; row in the minimap to jump to that line in the source buffer, drag with
;; mouse-1 to scrub the source view, or use the wheel / two-finger scroll
;; over the minimap to scroll the source buffer.
;;
;; Customise `diff-minimap-font-scale', `diff-minimap-width', and
;; `diff-minimap-side' to tweak the appearance.
;;
;;; Code:

(require 'cl-lib)
(require 'diff-mode)
(require 'pulse)
(require 'subr-x)

(defvar diff-hl-mode)
(defvar diff-refine-threshold)

(declare-function diff-hl-show-hunk "diff-hl-show-hunk" ())
(declare-function ediff-get-diff-overlay "ediff-util" (n buf-type))
(declare-function hs-show-block "hideshow" ())
(declare-function org-fold-show-context "org-fold" (&optional key))
(declare-function org-reveal "org" (&optional siblings))
(declare-function org-show-context "org" (&optional key))
(declare-function outline-show-entry "outline" ())
(declare-function smerge-refine-regions "smerge-mode"
                  (beg1 end1 beg2 end2 props-c
                        &optional preproc props-r props-a))

(defgroup diff-minimap nil
  "VSCode-style minimap showing diff regions across the entire buffer."
  :group 'tools)

(defcustom diff-minimap-font-scale 0.1
  "Fraction of default font height for the minimap. 1.0 = normal, 0.1 = tiny."
  :type 'float
  :group 'diff-minimap)

(defcustom diff-minimap-width 3
  "Width in characters of the diff-minimap side window (at the small font)."
  :type 'integer
  :group 'diff-minimap)

(defcustom diff-minimap-side 'right
  "Which side to display the diff-minimap window."
  :type '(choice (const left) (const right))
  :group 'diff-minimap)

(defcustom diff-minimap-viewport-style 'outline
  "How to render the viewport indicator in the minimap.
`outline'  — thin vibrant box outline around the viewport (the default).
`filled'   — solid background, with diff colours drawn on top.
`edge-bar' — subtle top and bottom bars.
`stipple'  — bitmap dot pattern fill and edge bars."
  :type '(choice (const :tag "Outline box (border around viewport)" outline)
                 (const :tag "Filled block (full background)" filled)
                 (const :tag "Edge bars (top and bottom)" edge-bar)
                 (const :tag "Stipple + edge bars (diffs visible)" stipple))
  :group 'diff-minimap)

(defcustom diff-minimap-stipple-pattern 'dots-sparse
  "Stipple bitmap for the `stipple' viewport style.
Predefined patterns or a custom plist (WIDTH HEIGHT DATA) where DATA
is a string of XBM bitmap bytes (left-to-right, top-to-bottom)."
  :type '(choice (const :tag "Sparse dots (~12%)" dots-sparse)
                 (const :tag "Diagonal lines (~25%)" diagonal)
                 (const :tag "Cross-hatch (~50%)" crosshatch)
                 (const :tag "Checkerboard (~25%)" checkerboard)
                 (const :tag "Dense dots (~25%)" dots-dense)
                 (list :tag "Custom"
                       (integer :tag "Width in pixels")
                       (integer :tag "Height in pixels")
                       (string :tag "XBM data")))
  :group 'diff-minimap)

(defcustom diff-minimap-diff-backend 'auto
  "Which backend to use for collecting diff data.
`auto' — try Ediff first, then `diff-hl', fall back to git.
`diff-hl' — use diff-hl overlays (requires `diff-hl-mode'); this is
            the backend to use for Subversion, Mercurial, Bazaar, and
            other VC systems supported by diff-hl.
`vc'    — use the git-based VC backend (git only).
`ediff' — use Ediff session diff overlays."
  :type '(choice (const :tag "Auto-detect (ediff > diff-hl > git)" auto)
                 (const :tag "diff-hl overlays" diff-hl)
                 (const :tag "VC (git)" vc)
                 (const :tag "Ediff session" ediff))
  :group 'diff-minimap)

(defcustom diff-minimap-diff-hl-colours t
  "Whether to use diff-hl fringe colours for the minimap.
When non-nil and the `diff-hl' backend is in use, added, changed, and
removed rows use the foreground colours of `diff-hl-insert',
`diff-hl-change', and `diff-hl-delete', so the minimap matches the
fringe indicators.  Set this to nil to keep the `diff-added',
`diff-changed', and `diff-removed' palette instead."
  :type 'boolean
  :group 'diff-minimap)

(defcustom diff-minimap-ignore-whitespace nil
  "How the git backend treats whitespace-only changes.
`nil'     — show all whitespace changes.
`at-eol'  — ignore changes in whitespace at the end of a line.
`change'  — ignore changes in the amount of whitespace, including
            leading and trailing whitespace.
`all'     — ignore all whitespace when comparing lines.

This option only affects the git/VC backend.  The `diff-hl' and Ediff
backends use their own whitespace settings."
  :type '(choice (const :tag "Show all whitespace changes" nil)
                 (const :tag "Ignore whitespace at end of line" at-eol)
                 (const :tag "Ignore changes in whitespace amount" change)
                 (const :tag "Ignore all whitespace" all))
  :group 'diff-minimap)

(defcustom diff-minimap-diff-algorithm 'default
  "Diff algorithm used by the git backend.
`default' leaves Git's configured algorithm unchanged.  `myers',
`minimal', `patience', and `histogram' pass the corresponding
`--diff-algorithm' value to git diff.

This option only affects the git/VC backend.  The `diff-hl' and Ediff
backends use their own comparison settings."
  :type '(choice (const :tag "Git default" default)
                 (const :tag "Myers" myers)
                 (const :tag "Minimal" minimal)
                 (const :tag "Patience" patience)
                 (const :tag "Histogram" histogram))
  :group 'diff-minimap)

(defcustom diff-minimap-fringe-indicators t
  "Whether to show diff indicators in the fringe of the source buffer.
When enabled, coloured fringe bitmaps appear on lines with changes,
using the same diff data backend as the minimap."
  :type 'boolean
  :group 'diff-minimap)

(defcustom diff-minimap-fringe-side 'left
  "Which fringe to show diff indicators in."
  :type '(choice (const :tag "Left fringe" left)
                 (const :tag "Right fringe" right))
  :group 'diff-minimap)

(defcustom diff-minimap-search-highlights t
  "Highlight isearch matches in the minimap as yellow bars.
Disabled when nil."
  :type 'boolean
  :group 'diff-minimap)

(defcustom diff-minimap-preview-width 50
  "Width in columns of the inline diff preview window."
  :type 'integer
  :group 'diff-minimap)

(defcustom diff-minimap-preview-side 'right
  "Which side to display the inline diff preview window."
  :type '(choice (const :tag "Left" left)
                 (const :tag "Right" right))
  :group 'diff-minimap)

(defcustom diff-minimap-wheel-scroll-lines 3
  "Number of source-buffer lines to scroll per wheel notch in the minimap."
  :type 'integer
  :group 'diff-minimap)

(defcustom diff-minimap-inline-preview nil
  "Whether opening and navigating the minimap shows editable inline diffs.
When nil (the default), opening the minimap only draws the fringe
indicators and leaves the source text unchanged.  When non-nil,
opening the minimap shows every diff hunk inline, and
`diff-minimap-next-hunk' / `diff-minimap-previous-hunk' ensure the
destination hunk is shown too, unless it was explicitly hidden with
`diff-minimap-show-hunk' or `diff-minimap-show-all-hunks'.  Removed
lines are read-only virtual text, while added/changed lines remain
ordinary editable buffer text."
  :type 'boolean
  :group 'diff-minimap)

(defcustom diff-minimap-inline-word-diff t
  "Whether inline hunks highlight word-level changes.
When non-nil, changed line groups are refined with the same
character-level comparison used by `diff-refine-hunk', highlighting
only the words and characters that actually changed."
  :type 'boolean
  :group 'diff-minimap)

(defcustom diff-minimap-reveal-hidden-content t
  "Whether hunk navigation reveals folded or invisible text.
When non-nil, jumping to a diff hunk unfolds the destination when it
is hidden inside an Org subtree, outline entry, hideshow block, or
other invisible overlay.  Both ends of the hunk are revealed so the
whole change can be inspected."
  :type 'boolean
  :group 'diff-minimap)

(defcustom diff-minimap-jump-on-activate nil
  "Where to move point when `diff-minimap-mode' is enabled.
`nil' leaves point alone, `first' jumps to the first diff hunk, and
`nearest' jumps to the hunk closest to point.  The jump only happens
when the buffer has diff hunks; switching back to a buffer that already
has the mode enabled does not move point again."
  :type '(choice (const :tag "Stay at point" nil)
                 (const :tag "First diff hunk" first)
                 (const :tag "Nearest diff hunk" nearest))
  :group 'diff-minimap)

(defcustom diff-minimap-collapse-context-lines 3
  "Unchanged lines kept visible around each diff hunk when collapsed.
Set this to 0 to show only the changed lines.  A numeric prefix
argument to `diff-minimap-toggle-collapse' overrides it for that
collapse."
  :type 'integer
  :group 'diff-minimap)

(defcustom diff-minimap-live-diff t
  "Whether to recompute the diff from unsaved buffer text while typing.
When non-nil, editing updates the minimap and any inline hunks after
`diff-minimap-live-diff-delay' seconds of idle time.  The live diff
compares the git HEAD version with the current buffer, so reverting the
text to its original state removes the inline hunks without saving."
  :type 'boolean
  :group 'diff-minimap)

(defcustom diff-minimap-live-diff-delay 0.2
  "Idle seconds before recomputing the live diff after an edit."
  :type 'number
  :group 'diff-minimap)

(defface diff-minimap-font
  '((t :height 0.4 :inherit default))
  "Face used for the minimap buffer — tiny font for fine-grained display."
  :group 'diff-minimap)

(defface diff-minimap-fringe-added
  '((t :foreground "#204d26"))
  "Face for added-line fringe indicator.
The foreground follows `diff-minimap-inline-added'."
  :group 'diff-minimap)

(defface diff-minimap-fringe-changed
  '((t :foreground "#4d4218"))
  "Face for changed-line fringe indicator.
The foreground follows `diff-minimap-inline-changed'."
  :group 'diff-minimap)

(defface diff-minimap-fringe-removed
  '((t :foreground "#5a1e1e"))
  "Face for removed-line fringe indicator.
The foreground follows `diff-minimap-inline-removed'."
  :group 'diff-minimap)

(defface diff-minimap-search-face
  '((t :background "#ffff00" :extend t))
  "Face for search-match highlights in the minimap."
  :group 'diff-minimap)

(defface diff-minimap-collapsed-face
  '((t :inherit shadow :italic t))
  "Face for the indicator shown where unchanged lines are collapsed."
  :group 'diff-minimap)

(defface diff-minimap-inline-removed
  '((((class color) (min-colors 88) (background dark))
     :background "#5a1e1e" :foreground "#ffb3b3" :extend t)
    (((class color) (min-colors 88) (background light))
     :background "#ffd7d5" :foreground "#82071e" :extend t)
    (t :background "#5a1e1e" :extend t))
  "Fallback face for removed lines shown as read-only virtual text inline.
Theme diff faces are preferred when they define a colour; this face is
used only when they do not."
  :group 'diff-minimap)

(defface diff-minimap-inline-added
  '((((class color) (min-colors 88) (background dark))
     :background "#204d26" :extend t)
    (((class color) (min-colors 88) (background light))
     :background "#ccffd8" :extend t)
    (t :background "#204d26" :extend t))
  "Fallback face for added lines in an editable inline diff.
Theme diff faces are preferred when they define a colour; this face is
used only when they do not."
  :group 'diff-minimap)

(defface diff-minimap-inline-changed
  '((((class color) (min-colors 88) (background dark))
     :background "#4d4218" :extend t)
    (((class color) (min-colors 88) (background light))
     :background "#ffe7c2" :extend t)
    (t :background "#4d4218" :extend t))
  "Fallback colour for changed-line minimap rows and fringe indicators.
Inline hunks use the added face for every inserted line, matching
`vc-diff'.  Theme `diff-changed' is preferred when it defines a
colour; this face is used only when it does not."
  :group 'diff-minimap)

(defface diff-minimap--inline-added-face
  '((t :inherit diff-minimap-inline-added))
  "Internal face for added inline lines.
`diff-minimap--cache-faces' updates it to the unified palette."
  :group 'diff-minimap)

(defface diff-minimap--inline-removed-face
  '((t :inherit diff-minimap-inline-removed))
  "Internal face for removed inline lines.
`diff-minimap--cache-faces' updates it to the unified palette."
  :group 'diff-minimap)

(defface diff-minimap-inline-word-added
  '((t :inherit diff-refine-added))
  "Face for word-level additions inside an inline diff."
  :group 'diff-minimap)

(defface diff-minimap-inline-word-removed
  '((t :inherit diff-refine-removed))
  "Face for word-level removals inside an inline diff."
  :group 'diff-minimap)

(defvar-local diff-minimap--last-tick nil
  "Buffer tick at last full render — for detecting content changes.")

(defvar-local diff-minimap--live-diff-timer nil
  "Buffer-local idle timer for a pending live diff refresh.")

(defvar-local diff-minimap--inline-active nil
  "Whether this buffer should keep inline hunks in sync with edits.")

(defvar-local diff-minimap--hidden-hunks nil
  "Markers at the starts of diff hunks explicitly hidden by the user.
These hunks stay collapsed during navigation and automatic refreshes
until they are shown again with `diff-minimap-show-hunk' or
`diff-minimap-show-all-hunks'.")

(defvar-local diff-minimap--collapsed nil
  "Whether unchanged regions are currently collapsed in this buffer.")

(defvar-local diff-minimap--collapse-context nil
  "Effective context lines for the current collapse.
Nil means use `diff-minimap-collapse-context-lines'.")

(defvar-local diff-minimap--collapse-overlays nil
  "Overlays hiding unchanged regions while `diff-minimap--collapsed' is non-nil.")

(defvar-local diff-minimap--collapsed-ranges nil
  "Visible source-line ranges for the current collapse, or nil.
Each range is (START . END), 1-indexed and inclusive.")

(defvar-local diff-minimap--last-visible-ranges nil
  "Visible source-line ranges used by the last minimap render.")

(defvar-local diff-minimap--last-display-deletions nil
  "Deletion segments included in the last minimap render.
Each segment is (VISIBLE-ORDINAL COUNT SOURCE-LINE); see
`diff-minimap--display-deletions'.")

(defvar-local diff-minimap--suspended-jump-preview nil
  "Cons (HUNK . TEXT) for a preview temporarily hidden during a jump.")

(defvar-local diff-minimap--deletion-markers nil
  "Deletion blocks from the last git diff collection.
Each entry is (LINE . COUNT), where COUNT old lines were deleted at
the new-file line LINE.  These markers let the minimap show the
removed side of replacement hunks, which has no new-file line range.")

(defvar-local diff-minimap--inline-suspended nil
  "Non-nil when inline hunks were hidden for an Ediff session.
The hunks are restored when the buffer is shown outside the Ediff
windows, so leaving the session with `tab-bar-history-back' brings
them back.")

(defvar-local diff-minimap--sidebar-intended nil
  "Whether this buffer wants the minimap sidebar shown.
The sidebar is hidden for buffers without local changes while this
remains non-nil, so switching back to a changed file restores it.
Only buffers with `diff-minimap-mode' enabled set this.")

(defvar-local diff-minimap--last-nrows nil
  "Minimap row count at last full render — for detecting window resizes.")

(defvar-local diff-minimap--last-geometry nil
  "Minimap geometry used by the last full render.")

(defvar-local diff-minimap--last-themes nil
  "Snapshot of `custom-enabled-themes' at last full render.")

(defvar-local diff-minimap--viewport-edge-top nil
  "Overlay for the top edge of the viewport (edge-bar/outline/stipple).")

(defvar-local diff-minimap--viewport-edge-bottom nil
  "Overlay for the bottom edge of the viewport (edge-bar/outline/stipple).")

(defvar-local diff-minimap--viewport-overlay nil
  "Overlay covering the full viewport (filled/stipple styles).")

(defvar-local diff-minimap--viewport-rail-overlays nil
  "Overlays drawing the side rails of the viewport (outline style).")

(defvar-local diff-minimap--cursor-overlay nil
  "Overlay highlighting the cursor row in the minimap buffer.")

(defvar diff-minimap--last-buffer nil
  "Last buffer shown in the minimap; used to detect switches.")

(defvar diff-minimap--buffer-name " *diff-minimap*"
  "Name of the hidden minimap buffer.")

(defvar diff-minimap--ediff-control-buffer nil
  "The active Ediff control buffer if rendering a dual-column minimap.")

(defvar diff-minimap--global-hooks-installed nil
  "Whether the global hooks and advice used by enabled buffers are installed.")

(defvar diff-minimap--ediff-visible nil
  "Whether the current Ediff session was visible at the last command.")

;; Cached face colours — recomputed in `diff-minimap--cache-faces'.
;; Theme diff colours win; the inline faces are the fallback palette.
(defvar diff-minimap--norm-bg "#1a1a1a")
(defvar diff-minimap--view-bg "#404060")
(defvar diff-minimap--view-fg "#ffffff")
(defvar diff-minimap--ins-bg  "#204d26")
(defvar diff-minimap--ins-fg  "#a6e3a1")
(defvar diff-minimap--chg-bg  "#4d4218")
(defvar diff-minimap--chg-fg  "#4d4218")
(defvar diff-minimap--del-bg  "#5a1e1e")
(defvar diff-minimap--del-fg  "#f38ba8")
(defvar diff-minimap--cur-bg  "#00ffff")

;; Stipple bitmap patterns for the `stipple' viewport style.
(defconst diff-minimap--stipple-dots-sparse
  (list 8 8 (apply #'string '(#x80 #x40 #x20 #x10 #x08 #x04 #x02 #x01)))
  "Diagonal single-pixel dots, ~12% coverage.")

(defconst diff-minimap--stipple-diagonal
  (list 8 8 (apply #'string '(#x81 #x42 #x24 #x18 #x18 #x24 #x42 #x81)))
  "Thin diagonal lines, ~25% coverage.")

(defconst diff-minimap--stipple-crosshatch
  (list 8 8 (apply #'string '(#xAA #x55 #xAA #x55 #xAA #x55 #xAA #x55)))
  "Cross-hatch (alternating pixel inversion), 50% coverage.")

(defconst diff-minimap--stipple-checkerboard
  (list 8 8 (apply #'string '(#xAA #x00 #xAA #x00 #xAA #x00 #xAA #x00)))
  "Checkerboard, 25% coverage.")

(defconst diff-minimap--stipple-dots-dense
  (list 8 8 (apply #'string '(#x88 #x22 #x88 #x22 #x88 #x22 #x88 #x22)))
  "Denser dot pattern, ~25% coverage.")

;; Fringe bitmaps for diff indicators.
(define-fringe-bitmap 'diff-minimap--bmp-added
  [255 255 255 255 255 255 255 255]
  nil nil '(center t))

(define-fringe-bitmap 'diff-minimap--bmp-changed
  [126 126 126 126 126 126 126 126]
  nil nil '(center t))

(define-fringe-bitmap 'diff-minimap--bmp-removed
  [60 60 60 60 60 60 60 60]
  nil nil '(center t))

(defun diff-minimap--resolve-stipple ()
  "Return the stipple bitmap data for `diff-minimap-stipple-pattern'."
  (pcase diff-minimap-stipple-pattern
    ('dots-sparse    diff-minimap--stipple-dots-sparse)
    ('diagonal       diff-minimap--stipple-diagonal)
    ('crosshatch     diff-minimap--stipple-crosshatch)
    ('checkerboard   diff-minimap--stipple-checkerboard)
    ('dots-dense     diff-minimap--stipple-dots-dense)
    ((and (pred listp) pat) pat)    ; custom (WIDTH HEIGHT DATA)
    (_               diff-minimap--stipple-dots-sparse)))

(defun diff-minimap--buffer-lines ()
  "Return the number of content lines in the current buffer.
Accounts for the trailing newline that Emacs adds on save."
  (let ((n (line-number-at-pos (point-max) t)))
    (if (save-excursion (goto-char (point-max)) (bolp))
        (max 1 (1- n))
      (max 1 n))))

(defun diff-minimap--visible-line-total (ranges)
  "Return the number of source lines covered by visible RANGES."
  (cl-loop for (start . end) in ranges
           sum (1+ (- end start))))

(defun diff-minimap--line-to-visible (line ranges)
  "Return the 1-based visible ordinal for source LINE in RANGES.
A line hidden between ranges snaps to the next visible line; a line
past the last range snaps to the last visible line."
  (let ((offset 0)
        (last-visible 1))
    (catch 'done
      (dolist (range ranges)
        (let ((start (car range))
              (end (cdr range)))
          (setq last-visible (+ offset (1+ (- end start))))
          (cond
           ((< line start) (throw 'done (1+ offset)))
           ((<= line end) (throw 'done (+ offset (1+ (- line start)))))
           (t (cl-incf offset (1+ (- end start)))))))
      (max 1 last-visible))))

(defun diff-minimap--visible-to-line (ordinal ranges)
  "Return the source line for 1-based visible ORDINAL in RANGES."
  (let ((remaining (max 1 ordinal))
        (last-line 1))
    (catch 'found
      (dolist (range ranges)
        (let* ((start (car range))
               (length (1+ (- (cdr range) start))))
          (setq last-line (cdr range))
          (if (<= remaining length)
              (throw 'found (+ start (1- remaining)))
            (cl-decf remaining length))))
      (max 1 last-line))))

(defun diff-minimap--visible-range-rows (start end scale nrows)
  "Return (FIRST . LAST) minimap rows covering visible lines START..END.
SCALE is visible lines per row and NROWS is the minimap height."
  (let* ((first (floor (/ (1- start) scale)))
         (last (max first (1- (ceiling (/ end scale))))))
    (cons (max 0 (min (1- nrows) first))
          (max 0 (min (1- nrows) last)))))

(defun diff-minimap--display-deletions (ranges markers)
  "Map deletion MARKERS into visible source-line RANGES.
Return (VISIBLE-ORDINAL COUNT SOURCE-LINE) segments in source order.
Each deletion is inserted immediately before its visible ordinal.  An
end-of-file deletion is inserted after the last visible source line."
  (let* ((last-line (cdr (car (last ranges))))
         (after-last (1+ (diff-minimap--visible-line-total ranges)))
         (ordered (sort (copy-sequence markers)
                        (lambda (a b) (< (car a) (car b)))))
         segments)
    (dolist (marker ordered (nreverse segments))
      (let ((line (car marker))
            (count (cdr marker)))
        (when (> count 0)
          (push (list (if (> line last-line)
                          after-last
                        (diff-minimap--line-to-visible line ranges))
                      count line)
                segments))))))

(defun diff-minimap--display-line-total (ranges deletions)
  "Return the total display lines in RANGES and DELETIONS."
  (+ (diff-minimap--visible-line-total ranges)
     (cl-loop for deletion in deletions sum (nth 1 deletion))))

(defun diff-minimap--line-to-display (line ranges deletions)
  "Return the display ordinal of source LINE in RANGES and DELETIONS."
  (let ((visible (diff-minimap--line-to-visible line ranges)))
    (+ visible
       (cl-loop for (position count _line) in deletions
                when (<= position visible) sum count))))

(defun diff-minimap--display-to-line (ordinal ranges deletions)
  "Map display ORDINAL to a source line in RANGES and DELETIONS.
Deleted lines map to the source insertion line instead of unrelated
earlier lines."
  (let ((ordinal (max 1 ordinal))
        (offset 0))
    (catch 'found
      (dolist (deletion deletions)
        (let* ((count (nth 1 deletion))
               (first (+ (car deletion) offset))
               (last (+ first count -1)))
          (when (< ordinal first)
            (throw 'found (diff-minimap--visible-to-line
                           (- ordinal offset) ranges)))
          (when (<= ordinal last)
            (throw 'found (nth 2 deletion)))
          (cl-incf offset count)))
      (diff-minimap--visible-to-line (- ordinal offset) ranges))))

(defun diff-minimap--deletion-block-ranges (deletions scale nrows)
  "Return row ranges for DELETIONS using SCALE and NROWS.
Each result is (FIRST-ROW LAST-ROW SOURCE-LINE).  The scale includes
both source lines and deleted lines, so blocks do not extend into
unrelated preceding content."
  (let ((offset 0)
        blocks)
    (dolist (deletion deletions (nreverse blocks))
      (let* ((count (nth 1 deletion))
             (first (+ (car deletion) offset))
             (last (+ first count -1))
             (rows (diff-minimap--visible-range-rows first last scale nrows)))
        (push (list (car rows) (cdr rows) (nth 2 deletion)) blocks)
        (cl-incf offset count)))))

(defun diff-minimap--face-colour (face attribute)
  "Return FACE's usable ATTRIBUTE as a colour string, or nil.
Inherited colours count, so a face that borrows from the theme still
matches what Emacs displays."
  (when (facep face)
    (let ((value (face-attribute face attribute nil t)))
      (and (stringp value)
           (color-name-to-rgb value)
           value))))

(defun diff-minimap--face-has-colour-p (face)
  "Return non-nil when FACE defines a foreground or background colour."
  (or (diff-minimap--face-colour face :foreground)
      (diff-minimap--face-colour face :background)))

(defun diff-minimap--diff-face-background (face fallback)
  "Return FACE's background colour, or FALLBACK when it has none."
  (or (diff-minimap--face-colour face :background)
      fallback))

(defun diff-minimap--diff-hl-palette-p ()
  "Return non-nil when the minimap should use diff-hl's fringe colours."
  (and diff-minimap-diff-hl-colours
       (not (diff-minimap--ediff-active-p))
       (or (eq diff-minimap-diff-backend 'diff-hl)
           (and (eq diff-minimap-diff-backend 'auto)
                (bound-and-true-p diff-hl-mode)))))

(defun diff-minimap--cache-faces ()
  "Compute and cache face colours used by the minimap.
Prefer the same `diff-added/changed/removed' faces that `vc-diff'
uses, then fall back to the inline hunk faces.  When the diff-hl
backend is active, use diff-hl's insert/change/delete fringe colours
for the minimap rows instead, so they match the fringe indicators."
  (let* ((fbg (lambda (f attr d)
                (if (facep f)
                    (let ((v (face-attribute f attr nil t)))
                      (if (and (stringp v) (color-name-to-rgb v))
                          v d))
                  d)))
         (diff-hl-palette (diff-minimap--diff-hl-palette-p))
         (hl-ins (and diff-hl-palette
                      (diff-minimap--face-colour 'diff-hl-insert :foreground)))
         (hl-chg (and diff-hl-palette
                      (diff-minimap--face-colour 'diff-hl-change :foreground)))
         (hl-del (and diff-hl-palette
                      (diff-minimap--face-colour 'diff-hl-delete :foreground)))
         (inline-ins (or (diff-minimap--face-colour
                          'diff-minimap-inline-added :background)
                         "#204d26"))
         (inline-chg (or (diff-minimap--face-colour
                          'diff-minimap-inline-changed :background)
                         "#4d4218"))
         (inline-del (or (diff-minimap--face-colour
                          'diff-minimap-inline-removed :background)
                         "#5a1e1e"))
         (inline-ins-bg
          (if (diff-minimap--face-has-colour-p 'diff-added)
              (diff-minimap--diff-face-background 'diff-added inline-ins)
            inline-ins))
         (inline-del-bg
          (if (diff-minimap--face-has-colour-p 'diff-removed)
              (diff-minimap--diff-face-background 'diff-removed inline-del)
            inline-del))
         (ins-face (and (diff-minimap--face-has-colour-p 'diff-added)
                        'diff-added))
         (chg-face (and (diff-minimap--face-has-colour-p 'diff-changed)
                        'diff-changed))
         (del-face (and (diff-minimap--face-has-colour-p 'diff-removed)
                        'diff-removed)))
    (setq diff-minimap--norm-bg
          (funcall fbg 'default :background
                   (let ((bg (frame-parameter nil 'background-color)))
                     (if (and (stringp bg) (color-name-to-rgb bg))
                         bg
                       "#1a1a1a"))))
    (setq diff-minimap--view-bg (funcall fbg 'region :background "#404060"))
    (setq diff-minimap--view-fg (funcall fbg 'default :foreground "#ffffff"))
    (setq diff-minimap--ins-bg
          (or hl-ins
              (if ins-face
                  (diff-minimap--diff-face-background ins-face inline-ins)
                inline-ins)))
    (setq diff-minimap--chg-bg
          (or hl-chg
              (if chg-face
                  (diff-minimap--diff-face-background chg-face inline-chg)
                inline-chg)))
    (setq diff-minimap--del-bg
          (or hl-del
              (if del-face
                  (diff-minimap--diff-face-background del-face inline-del)
                inline-del)))
    (setq diff-minimap--ins-fg
          (or hl-ins
              (and ins-face (diff-minimap--face-colour ins-face :foreground))
              diff-minimap--ins-bg))
    (setq diff-minimap--chg-fg
          (or hl-chg diff-minimap--ins-fg))
    (setq diff-minimap--del-fg
          (or hl-del
              (and del-face (diff-minimap--face-colour del-face :foreground))
              (diff-minimap--face-colour 'diff-minimap-inline-removed :foreground)
              diff-minimap--del-bg))
    (setq diff-minimap--cur-bg  (funcall fbg 'cursor :background "#00ffff"))
    (set-face-attribute 'diff-minimap--inline-added-face nil
                        :inherit (or ins-face 'diff-minimap-inline-added)
                        :foreground 'unspecified
                        :background inline-ins-bg)
    (set-face-attribute 'diff-minimap--inline-removed-face nil
                        :inherit (or del-face 'diff-minimap-inline-removed)
                        :foreground 'unspecified
                        :background inline-del-bg)
    (when diff-minimap-fringe-indicators
      (set-face-foreground 'diff-minimap-fringe-added diff-minimap--ins-fg nil)
      ;; Keep the distinct modified-line bitmap shape while matching the
      ;; minimap's changed-row colour.
      (set-face-foreground 'diff-minimap-fringe-changed diff-minimap--chg-fg nil)
      (set-face-foreground 'diff-minimap-fringe-removed diff-minimap--del-fg nil))))


;;; Diff data backends

(defun diff-minimap--backend-available-p ()
  "Return t if the configured diff backend is available."
  (if (and diff-minimap--ediff-control-buffer (buffer-live-p diff-minimap--ediff-control-buffer))
      t
    (pcase diff-minimap-diff-backend
      ('diff-hl (bound-and-true-p diff-hl-mode))
      ('vc (and (buffer-file-name) (executable-find "git")))
      ('ediff (diff-minimap--ediff-active-p))
      ('auto (or (diff-minimap--ediff-active-p)
                 (bound-and-true-p diff-hl-mode)
                 (and (buffer-file-name) (executable-find "git")))))))

(defun diff-minimap--collect-diff-data ()
  "Collect diff data from the configured backend.
Returns a list of (TYPE START-LINE END-LINE) where TYPE is
`added', `changed', or `removed', and START-LINE/END-LINE are
1-indexed inclusive line numbers in the current buffer.
Returns nil when no backend is available or no changes exist."
  (setq diff-minimap--deletion-markers nil)
  (pcase diff-minimap-diff-backend
    ('diff-hl (diff-minimap--collect-from-diff-hl))
    ('vc (diff-minimap--collect-from-vc))
    ('ediff (diff-minimap--collect-from-ediff))
    ('auto (or (diff-minimap--collect-from-ediff)
               (diff-minimap--collect-from-diff-hl)
               (diff-minimap--collect-from-vc)))))

(defun diff-minimap--collect-from-diff-hl ()
  "Collect diff data from `diff-hl' overlays.
Returns a list of (TYPE START-LINE END-LINE) or nil."
  (when (bound-and-true-p diff-hl-mode)
    (let ((result nil))
      (dolist (ov (overlays-in (point-min) (point-max)))
        (let ((ty (overlay-get ov 'diff-hl-hunk-type)))
          (when (or ty (overlay-get ov 'diff-hl-hunk))
            (let* ((st (overlay-start ov))
                   (en (overlay-end ov))
                   (raw-ty (or ty 'change))
                   (ty (pcase (format "%s" raw-ty)
                        ((or "insert" "add" "added") 'added)
                        ((or "delete" "removed" "remove") 'removed)
                        (_ 'changed))))
              (when (and st en)
                (save-excursion
                  (goto-char st)
                  (let* ((sl (line-number-at-pos))
                         (el (if (eq ty 'removed) sl
                               (progn (goto-char en)
                                      (if (bolp) (1- (line-number-at-pos))
                                        (line-number-at-pos))))))
                    (push (list ty sl el) result))))))))
      (sort result (lambda (a b) (< (nth 1 a) (nth 1 b)))))))

(defun diff-minimap--git-output (&rest args)
  "Run git with ARGS and return its stdout as a string, or nil.
ARGS is passed directly to `process-file', so file names containing
spaces or shell metacharacters are safe."
  (ignore-errors
    (with-temp-buffer
      (let ((exit-code (apply #'process-file "git" nil t nil args)))
        (unless (<= exit-code 1)
          (error "git command failed: exit %d" exit-code)))
      (let ((s (buffer-string)))
        (unless (string-empty-p s) s)))))

(defun diff-minimap--git-diff-options ()
  "Return extra git diff arguments from the diff-minimap options.
The result is a list of strings suitable for appending to a git diff
command.  Whitespace and algorithm settings only apply to the git/VC
backend."
  (append
   (pcase diff-minimap-ignore-whitespace
     ('at-eol '("--ignore-space-at-eol"))
     ('change '("--ignore-space-change"))
     ('all '("--ignore-all-space"))
     (_ nil))
   (pcase diff-minimap-diff-algorithm
     ('myers '("--diff-algorithm=myers"))
     ('minimal '("--diff-algorithm=minimal"))
     ('patience '("--diff-algorithm=patience"))
     ('histogram '("--diff-algorithm=histogram"))
     (_ nil))))

(defun diff-minimap--git-toplevel ()
  "Return the absolute git work tree root for `default-directory', or nil."
  (let ((root (diff-minimap--git-output "rev-parse" "--show-toplevel")))
    (when root
      (string-trim root))))

(defun diff-minimap--git-file-context (file)
  "Return (ROOT . REL-FILE) for FILE in its git work tree, or nil.
ROOT is the absolute work tree root and REL-FILE is relative to it."
  (let* ((default-directory (file-name-directory file))
         (root (diff-minimap--git-toplevel)))
    (when root
      (cons root (file-relative-name file root)))))

(defun diff-minimap--collect-from-vc ()
  "Collect diff data using git.
Returns a list of (TYPE START-LINE END-LINE) or nil."
  (when-let* ((file (buffer-file-name))
              (context (diff-minimap--git-file-context file))
              (root (car context))
              (rel-file (cdr context)))
    (let ((default-directory root))
      (let ((output (or (diff-minimap--current-patch file)
                        ;; Only fall back to the index when the live buffer
                        ;; is not the source: otherwise reverted unsaved text
                        ;; would keep showing staged changes.
                        (unless (and diff-minimap-live-diff
                                     (buffer-modified-p))
                          (apply #'diff-minimap--git-output
                                 "diff" "--no-color" "--unified=0" "--cached"
                                 (append (diff-minimap--git-diff-options)
                                         (list "--" rel-file)))))))
        (when output
          (diff-minimap--parse-git-diff (split-string output "\n" t)))))))

(defun diff-minimap--buffer-diff (rel-file)
  "Return a unified diff between HEAD and the current buffer text.
REL-FILE is relative to the git work tree root in `default-directory'.
Returns nil outside a git work tree or when the buffer matches HEAD."
  (when (diff-minimap--git-output "rev-parse" "--is-inside-work-tree")
    (let* ((head (or (ignore-errors
                       (diff-minimap--git-output
                        "show" (concat "HEAD:" rel-file)))
                     ""))
           (content (save-restriction
                      (widen)
                      (buffer-substring-no-properties (point-min) (point-max))))
           (old-file (make-temp-file "diff-minimap-old-"))
           (new-file (make-temp-file "diff-minimap-new-")))
      (unwind-protect
          (progn
            (let ((diff-minimap-live-diff nil))
              (with-temp-file old-file
                (insert head))
              (with-temp-file new-file
                (insert content)))
            (apply #'diff-minimap--git-output
                   "diff" "--no-index" "--no-color" "--unified=0"
                   (append (diff-minimap--git-diff-options)
                           (list old-file new-file))))
        (ignore-errors (delete-file old-file))
        (ignore-errors (delete-file new-file))))))

(defun diff-minimap--current-patch (file)
  "Return a unified diff for FILE, using the live buffer when appropriate.
When `diff-minimap-live-diff' is non-nil and the current buffer is
modified, compare HEAD with the buffer text.  Otherwise compare HEAD
with the saved file."
  (when-let* ((context (diff-minimap--git-file-context file))
              (root (car context))
              (rel-file (cdr context)))
    (let ((default-directory root))
      (if (and diff-minimap-live-diff
               (buffer-modified-p))
          (diff-minimap--buffer-diff rel-file)
        (apply #'diff-minimap--git-output
               "diff" "--no-color" "--unified=0"
               (append (diff-minimap--git-diff-options)
                       (list "HEAD" "--" rel-file)))))))

(defun diff-minimap--hunk-deletion-markers (hunk-lines hunk-new-start)
  "Return deletion markers for HUNK-LINES.
Each marker is (NEW-LINE . COUNT).  HUNK-NEW-START is the hunk's
new-file start line, used for pure-deletion hunks."
  (let ((markers nil)
        (point nil)
        (count 0)
        (has-plus (cl-some (lambda (line)
                             (string= (car line) "+"))
                           hunk-lines)))
    (cl-labels ((flush ()
                  (when point
                    (push (cons (if has-plus point (1+ hunk-new-start))
                                count)
                          markers)
                    (setq point nil count 0))))
      (dolist (line hunk-lines)
        (pcase (car line)
          ("-" (unless point (setq point (cdr line)))
               (cl-incf count))
          ((or "+" " ") (flush))))
      (flush))
    (nreverse markers)))

(defun diff-minimap--parse-git-diff (lines)
  "Parse git diff LINES and return list of (TYPE START END).
Each type is `added', `changed', or `removed' with 1-indexed
inclusive line numbers in the current buffer."
  (setq diff-minimap--deletion-markers nil)
  (let ((result nil)
        (new-line nil)
        (hunk-lines nil)
        (hunk-new-start nil))
    (dolist (line lines)
      (cond
       ((string-match "^@@ -\\([0-9]+\\),?\\([0-9]*\\) \\+\\([0-9]+\\),?\\([0-9]*\\) @@" line)
        (when hunk-lines
          (setq hunk-lines (nreverse hunk-lines))
          (setq diff-minimap--deletion-markers
                (nconc diff-minimap--deletion-markers
                       (diff-minimap--hunk-deletion-markers
                        hunk-lines hunk-new-start)))
          (setq result (nconc result
                              (diff-minimap--process-hunk-lines
                               hunk-lines hunk-new-start)))
          (setq hunk-lines nil))
        (setq new-line (string-to-number (match-string 3 line))
              hunk-new-start new-line))
       (new-line
        (push (cons (substring line 0 1) new-line) hunk-lines)
        (when (string-match "^\\([+ ]\\)" line)
          (cl-incf new-line)))))
    (when hunk-lines
      (setq hunk-lines (nreverse hunk-lines))
      (setq diff-minimap--deletion-markers
            (nconc diff-minimap--deletion-markers
                   (diff-minimap--hunk-deletion-markers
                    hunk-lines hunk-new-start)))
      (setq result (nconc result
                          (diff-minimap--process-hunk-lines
                           hunk-lines hunk-new-start))))
    (diff-minimap--merge-ranges result)))

(defun diff-minimap--process-hunk-lines (hunk-lines hunk-new-start)
  "Process HUNK-LINES and return changes list.
HUNK-LINES is a list of (PREFIX . NEW-LINE-NUM).
HUNK-NEW-START is the starting new-line number."
  (let ((has-minus (cl-some (lambda (l) (string= (car l) "-")) hunk-lines))
        (has-plus (cl-some (lambda (l) (string= (car l) "+")) hunk-lines))
        (result nil)
        (current-type nil)
        (current-start nil)
        (current-end nil))
    (when has-plus
      (let ((type (if has-minus 'changed 'added)))
        (dolist (hl hunk-lines)
          (when (string= (car hl) "+")
            (let ((line (cdr hl)))
              (if (and (eq type current-type) (= line (1+ current-end)))
                  (setq current-end line)
                (when current-type
                  (push (list current-type current-start current-end) result))
                (setq current-type type
                      current-start line
                      current-end line)))))
        (when current-type
          (push (list current-type current-start current-end) result))))
    (when (and has-minus (not has-plus))
      (push (list 'removed (1+ hunk-new-start) (1+ hunk-new-start)) result))
    (nreverse result)))

(defun diff-minimap--ediff-active-p ()
  "Return t if the current buffer is part of an active Ediff session.
Checks for overlays placed by Ediff on diff regions."
  (catch 'found
    (dolist (ov (overlays-in (point-min) (point-max)))
      (when (overlay-get ov 'ediff-diff-num)
        (throw 'found t)))))

(defun diff-minimap--collect-from-ediff (&optional buf)
  "Collect diff data from Ediff overlays in BUF (or current buffer).
Returns a list of (TYPE START-LINE END-LINE) where TYPE is always
`changed', or nil if no Ediff session is active."
  (with-current-buffer (or buf (current-buffer))
    (let ((result nil))
      (dolist (ov (overlays-in (point-min) (point-max)))
        (when (overlay-get ov 'ediff-diff-num)
          (let* ((st (overlay-start ov))
                 (en (overlay-end ov)))
            (when (and st en (> en st))
              (save-excursion
                (let ((sl (progn (goto-char st) (line-number-at-pos)))
                      (el (progn (goto-char en)
                                 (if (bolp) (1- (line-number-at-pos))
                                   (line-number-at-pos)))))
                  (push (list 'changed sl el) result)))))))
      (diff-minimap--merge-ranges (nreverse result)))))

(defun diff-minimap--merge-ranges (changes)
  "Merge adjacent ranges of the same type in CHANGES."
  (when changes
    (let ((merged (list (car changes))))
      (dolist (c (cdr changes) (nreverse merged))
        (let* ((last (car merged))
               (l-type (car last))
               (l-end (nth 2 last))
               (c-type (car c))
               (c-start (nth 1 c))
               (c-end (nth 2 c)))
          (if (and (eq l-type c-type) (<= c-start (1+ l-end)))
              (setcdr (cdr last) (list (max l-end c-end)))
            (push c merged)))))))


;;; Fringe indicators

(defun diff-minimap--fringe-display (bmp face)
  "Return fringe display spec for bitmap BMP using FACE."
  (if (eq diff-minimap-fringe-side 'left)
      `(left-fringe ,bmp ,face)
    `(right-fringe ,bmp ,face)))

(defun diff-minimap--fringe-clear ()
  "Remove all fringe indicator overlays from the current buffer."
  (dolist (ov (overlays-in (point-min) (point-max)))
    (when (overlay-get ov 'diff-minimap-fringe)
      (delete-overlay ov))))

(defun diff-minimap--fringe-update (diff-data)
  "Create fringe indicator overlays from DIFF-DATA.
DIFF-DATA is a list of (TYPE START END) as returned by
`diff-minimap--collect-diff-data'.  Removes old fringe overlays first."
  (diff-minimap--fringe-clear)
  (when diff-minimap-fringe-indicators
    (let ((last-line (diff-minimap--buffer-lines)))
      (dolist (change diff-data)
        (let* ((ty (car change))
               (start (max 1 (min last-line (nth 1 change))))
               (end (max 1 (min last-line (nth 2 change))))
               (bmp (pcase ty
                      ('added 'diff-minimap--bmp-added)
                      ('changed 'diff-minimap--bmp-changed)
                      ('removed 'diff-minimap--bmp-removed)))
               (face (pcase ty
                       ('added 'diff-minimap-fringe-added)
                       ('changed 'diff-minimap-fringe-changed)
                       ('removed 'diff-minimap-fringe-removed))))
          (when bmp
            (save-excursion
              (goto-char (point-min))
              (forward-line (1- start))
              (cl-loop for l from start to end
                       do (let* ((beg (line-beginning-position))
                                 (ov-end (min (point-max) (1+ beg)))
                                 (ov (make-overlay beg ov-end)))
                            (overlay-put ov 'before-string
                                         (propertize " " 'display
                                                     (diff-minimap--fringe-display bmp face)))
                            (overlay-put ov 'diff-minimap-fringe t))
                       (forward-line 1)))))))))

(defun diff-minimap--row->pos (row)
  "Return buffer position at the start of minimap ROW (0-indexed)."
  (save-excursion
    (goto-char (point-min))
    (forward-line row)
    (point)))

(defun diff-minimap--pin-window (win)
  "Keep minimap WIN at the beginning of its overview buffer."
  (when (window-live-p win)
    (with-current-buffer (window-buffer win)
      (unless (= (window-point win) (point-min))
        (set-window-point win (point-min)))
      (unless (= (window-start win) (point-min))
        (set-window-start win (point-min) t))
      (unless (zerop (window-vscroll win t))
        (set-window-vscroll win 0 t)))))

(defun diff-minimap--clear-overlays ()
  "Remove all diff-minimap overlays (viewport, rails, cursor, diffs)."
  (dolist (ov (overlays-in (point-min) (point-max)))
    (when (overlay-get ov 'diff-minimap-overlay)
      (delete-overlay ov)))
  (setq diff-minimap--viewport-edge-top nil
        diff-minimap--viewport-edge-bottom nil
        diff-minimap--viewport-overlay nil
        diff-minimap--viewport-rail-overlays nil
        diff-minimap--cursor-overlay nil))

(defun diff-minimap--make-rail-overlay (beg end mm-buf)
  "Return a one-character rail overlay from BEG to END in MM-BUF."
  (let ((ov (make-overlay beg end mm-buf)))
    (overlay-put ov 'diff-minimap-overlay t)
    (overlay-put ov 'face `(:background ,diff-minimap--view-fg))
    (overlay-put ov 'priority 5)
    ov))

(defun diff-minimap--clear-viewport-rails ()
  "Delete all outline-style viewport rail overlays."
  (dolist (ov diff-minimap--viewport-rail-overlays)
    (when (overlay-buffer ov)
      (delete-overlay ov)))
  (setq diff-minimap--viewport-rail-overlays nil))

(defun diff-minimap--draw-viewport-rails (ws-row we-row mm-buf)
  "Draw one-character side rails for the `outline' viewport style.
Rails run down both edges of every minimap row from WS-ROW to
WE-ROW in MM-BUF, forming the left and right borders of the
viewport box.  Rows are padded to at least the window's pixel width,
so the last character carries the visible right edge even when the
width is not an exact multiple of the character width; placing the
right rail there keeps it flush with the top and bottom borders.
Overlays are pooled: moving the viewport reuses them instead of
recreating, so updates stay cheap even when the viewport covers most
of the sidebar."
  (let ((slots nil))
    (dotimes (i (1+ (- we-row ws-row)))
      (let* ((row (+ ws-row i))
             (bol (diff-minimap--row->pos row))
             (eol (diff-minimap--row->pos (1+ row)))
             (w (- eol bol 1))
             (right (1- w)))
        ;; Left rail: the first character of the row.
        (push (cons bol (min (1+ bol) (1- eol))) slots)
        ;; Right rail: the last character of the row, including the
        ;; partial column that can extend past the window's right
        ;; edge.  The old last-fully-visible column stopped short of
        ;; the edge whenever the pixel width was not a multiple of the
        ;; character width.
        (when (and (>= w 2) (>= right 1))
          (push (cons (+ bol right)
                      (min (1+ (+ bol right)) (1- eol)))
                slots))))
    (setq slots (nreverse slots))
    (let ((existing diff-minimap--viewport-rail-overlays)
          (kept nil))
      (while slots
        (let ((slot (pop slots)))
          (if existing
              (let ((ov (pop existing)))
                (move-overlay ov (car slot) (cdr slot) mm-buf)
                (push ov kept))
            (push (diff-minimap--make-rail-overlay
                   (car slot) (cdr slot) mm-buf)
                  kept))))
      (dolist (ov existing)
        (delete-overlay ov))
      (setq diff-minimap--viewport-rail-overlays (nreverse kept)))))

(defun diff-minimap--viewport-top-face (at-top &optional color)
  "Return the face for the top viewport border.
AT-TOP non-nil draws a strike-through on the first minimap row.  There
is no preceding row to underline there, and with the tiny minimap font
the strike-through sits at the very top of the row without increasing
its height.  Otherwise draw an underline below the preceding row.
COLOR is the border colour, or nil for the default foreground."
  (let ((attribute (if at-top :strike-through :underline)))
    (if color
        (list attribute color :extend t)
      (list attribute t :extend t))))

(defun diff-minimap--update-viewport ()
  "Update viewport and cursor overlays in the minimap buffer.
Called on every command — cheap overlay moves, not a full rebuild."
  (let* ((mm-buf (get-buffer diff-minimap--buffer-name))
         (mm-win (and mm-buf (get-buffer-window mm-buf 0)))
         (this-buf (current-buffer))
         (ediff-active (and diff-minimap--ediff-control-buffer
                            (buffer-live-p diff-minimap--ediff-control-buffer)))
         (a-buf (and ediff-active (with-current-buffer diff-minimap--ediff-control-buffer (bound-and-true-p ediff-buffer-A))))
         (b-buf (and ediff-active (with-current-buffer diff-minimap--ediff-control-buffer (bound-and-true-p ediff-buffer-B))))
         (dual-col (and a-buf (buffer-live-p a-buf) b-buf (buffer-live-p b-buf))))
    (when mm-win
      (diff-minimap--pin-window mm-win)
      (with-current-buffer this-buf
         (let* ((ranges (unless dual-col
                           (or diff-minimap--last-visible-ranges
                               (list (cons 1 (diff-minimap--buffer-lines))))))
                (deletions (unless dual-col diff-minimap--last-display-deletions))
                (total (if dual-col
                           (nth 0 (with-current-buffer diff-minimap--ediff-control-buffer (diff-minimap--collect-ediff-dual)))
                         (diff-minimap--display-line-total ranges deletions)))
                (nrows (or diff-minimap--last-nrows 1))
                (scale (/ (float total) nrows))
                (ws-win (if dual-col (get-buffer-window a-buf 0) (get-buffer-window this-buf 0)))
                (pt-line (if dual-col
                             (diff-minimap--physical-to-virtual-A (with-current-buffer a-buf (line-number-at-pos)) diff-minimap--ediff-control-buffer)
                           (diff-minimap--line-to-display
                            (line-number-at-pos) ranges deletions)))
                (cur-row (min (1- nrows)
                              (floor (/ (1- pt-line) scale))))
                (vis-rows (max 1 (ceiling (window-text-height (or ws-win (selected-window))) scale)))
                (ws-row (let ((from-start (max 0 (floor (/ (1- (if dual-col
                                                                   (diff-minimap--physical-to-virtual-A
                                                                    (with-current-buffer a-buf
                                                                      (line-number-at-pos (window-start ws-win)))
                                                                    diff-minimap--ediff-control-buffer)
                                                                 (diff-minimap--line-to-display
                                                                  (line-number-at-pos (window-start ws-win))
                                                                  ranges deletions)))
                                                          scale)))))
                          ;; When window-start is stale (e.g. after
                          ;; beginning-of-buffer during post-command-hook)
                          ;; the cursor falls outside the old viewport.
                          ;; Fall back to centering around the cursor.
                           (if (or (< cur-row from-start)
                                   (> cur-row (+ from-start vis-rows)))
                              (max 0 (- cur-row (/ vis-rows 2)))
                            from-start)))
                (we-row (min (1- nrows) (+ ws-row vis-rows))))
            (with-current-buffer mm-buf
              (pcase diff-minimap-viewport-style
                ('edge-bar
                 (when diff-minimap--viewport-overlay
                   (delete-overlay diff-minimap--viewport-overlay)
                   (setq diff-minimap--viewport-overlay nil))
                 (diff-minimap--clear-viewport-rails)
                 ;; Draw the top boundary beneath the preceding row.  At
                 ;; the top of the file there is no such row, so use a
                 ;; strike-through on row 0; it sits at the top of the
                 ;; tiny row without increasing the row height.
                 (let ((top-row (max 0 (1- ws-row))))
                   (if diff-minimap--viewport-edge-top
                       (move-overlay diff-minimap--viewport-edge-top
                                     (diff-minimap--row->pos top-row)
                                     (diff-minimap--row->pos (1+ top-row))
                                     mm-buf)
                     (setq diff-minimap--viewport-edge-top
                           (make-overlay (diff-minimap--row->pos top-row)
                                         (diff-minimap--row->pos (1+ top-row))
                                         mm-buf))
                     (overlay-put diff-minimap--viewport-edge-top
                                  'diff-minimap-overlay t)))
                 (overlay-put diff-minimap--viewport-edge-top 'face
                              (diff-minimap--viewport-top-face
                               (zerop ws-row)))
                 (overlay-put diff-minimap--viewport-edge-top 'priority 5)
                 (if diff-minimap--viewport-edge-bottom
                     (move-overlay diff-minimap--viewport-edge-bottom
                                   (diff-minimap--row->pos we-row)
                                   (diff-minimap--row->pos (1+ we-row))
                                   mm-buf)
                   (setq diff-minimap--viewport-edge-bottom
                         (make-overlay (diff-minimap--row->pos we-row)
                                       (diff-minimap--row->pos (1+ we-row))
                                       mm-buf))
                   (overlay-put diff-minimap--viewport-edge-bottom
                                'diff-minimap-overlay t))
                 (overlay-put diff-minimap--viewport-edge-bottom 'face
                              '(:underline t :extend t))
                 (overlay-put diff-minimap--viewport-edge-bottom 'priority 5))
                ('filled
                 (when diff-minimap--viewport-edge-top
                   (delete-overlay diff-minimap--viewport-edge-top)
                   (setq diff-minimap--viewport-edge-top nil))
                 (when diff-minimap--viewport-edge-bottom
                   (delete-overlay diff-minimap--viewport-edge-bottom)
                   (setq diff-minimap--viewport-edge-bottom nil))
                 (diff-minimap--clear-viewport-rails)
                 (if diff-minimap--viewport-overlay
                     (move-overlay diff-minimap--viewport-overlay
                                   (diff-minimap--row->pos ws-row)
                                   (diff-minimap--row->pos (1+ we-row))
                                   mm-buf)
                   (setq diff-minimap--viewport-overlay
                         (make-overlay (diff-minimap--row->pos ws-row)
                                       (diff-minimap--row->pos (1+ we-row))
                                       mm-buf))
                   (overlay-put diff-minimap--viewport-overlay
                                'diff-minimap-overlay t))
                 (overlay-put diff-minimap--viewport-overlay 'face
                               `(:background ,diff-minimap--view-bg :extend t))
                  ;; Below diff overlays (priority 3) so diffs show through.
                  (overlay-put diff-minimap--viewport-overlay 'priority 1))
                ('outline
                 (when diff-minimap--viewport-overlay
                   (delete-overlay diff-minimap--viewport-overlay)
                   (setq diff-minimap--viewport-overlay nil))
                 ;; Top and bottom borders reuse the edge overlays with
                 ;; a vibrant one-pixel line, like `edge-bar'.  At the
                 ;; top of the file there is no preceding row to
                 ;; underline, so the top uses a strike-through on row 0;
                 ;; an overline would increase tiny row heights on GUI
                 ;; frames.  Priority 5 keeps them above the diff rows.
                 (let ((top-row (max 0 (1- ws-row))))
                   (if diff-minimap--viewport-edge-top
                       (move-overlay diff-minimap--viewport-edge-top
                                     (diff-minimap--row->pos top-row)
                                     (diff-minimap--row->pos (1+ top-row))
                                     mm-buf)
                     (setq diff-minimap--viewport-edge-top
                           (make-overlay (diff-minimap--row->pos top-row)
                                         (diff-minimap--row->pos (1+ top-row))
                                         mm-buf))
                     (overlay-put diff-minimap--viewport-edge-top
                                  'diff-minimap-overlay t)))
                 (overlay-put diff-minimap--viewport-edge-top 'face
                              (diff-minimap--viewport-top-face
                               (zerop ws-row) diff-minimap--view-fg))
                 (overlay-put diff-minimap--viewport-edge-top 'priority 5)
                 (if diff-minimap--viewport-edge-bottom
                     (move-overlay diff-minimap--viewport-edge-bottom
                                   (diff-minimap--row->pos we-row)
                                   (diff-minimap--row->pos (1+ we-row))
                                   mm-buf)
                   (setq diff-minimap--viewport-edge-bottom
                         (make-overlay (diff-minimap--row->pos we-row)
                                       (diff-minimap--row->pos (1+ we-row))
                                       mm-buf))
                   (overlay-put diff-minimap--viewport-edge-bottom
                                'diff-minimap-overlay t))
                 (overlay-put diff-minimap--viewport-edge-bottom 'face
                              `(:underline ,diff-minimap--view-fg :extend t))
                 (overlay-put diff-minimap--viewport-edge-bottom 'priority 5)
                 (diff-minimap--draw-viewport-rails ws-row we-row mm-buf))
                 ('stipple
                 (diff-minimap--clear-viewport-rails)
                 (if diff-minimap--viewport-overlay
                     (move-overlay diff-minimap--viewport-overlay
                                   (diff-minimap--row->pos ws-row)
                                   (diff-minimap--row->pos (1+ we-row))
                                   mm-buf)
                   (setq diff-minimap--viewport-overlay
                         (make-overlay (diff-minimap--row->pos ws-row)
                                       (diff-minimap--row->pos (1+ we-row))
                                       mm-buf))
                   (overlay-put diff-minimap--viewport-overlay
                                'diff-minimap-overlay t))
                 (overlay-put diff-minimap--viewport-overlay 'face
                               `(:stipple ,(diff-minimap--resolve-stipple) :extend t))
                  ;; Below diff overlays (priority 3) so diffs show through.
                  (overlay-put diff-minimap--viewport-overlay 'priority 2)
                 ;; Edge bars on top of the stipple fill
                 (if diff-minimap--viewport-edge-top
                     (move-overlay diff-minimap--viewport-edge-top
                                   (diff-minimap--row->pos ws-row)
                                   (diff-minimap--row->pos (1+ ws-row))
                                   mm-buf)
                   (setq diff-minimap--viewport-edge-top
                         (make-overlay (diff-minimap--row->pos ws-row)
                                       (diff-minimap--row->pos (1+ ws-row))
                                       mm-buf))
                   (overlay-put diff-minimap--viewport-edge-top
                                'diff-minimap-overlay t))
                 (overlay-put diff-minimap--viewport-edge-top 'face
                               `(:background ,diff-minimap--view-bg :extend t))
                 (overlay-put diff-minimap--viewport-edge-top 'priority 5)
                 (if diff-minimap--viewport-edge-bottom
                     (move-overlay diff-minimap--viewport-edge-bottom
                                   (diff-minimap--row->pos we-row)
                                   (diff-minimap--row->pos (1+ we-row))
                                   mm-buf)
                   (setq diff-minimap--viewport-edge-bottom
                         (make-overlay (diff-minimap--row->pos we-row)
                                       (diff-minimap--row->pos (1+ we-row))
                                       mm-buf))
                   (overlay-put diff-minimap--viewport-edge-bottom
                                'diff-minimap-overlay t))
                 (overlay-put diff-minimap--viewport-edge-bottom 'face
                               `(:background ,diff-minimap--view-bg :extend t))
                  (overlay-put diff-minimap--viewport-edge-bottom 'priority 5)))
              ;; Cursor — 2-char left marker, always refresh face colour
             (let ((cursor-end (+ (diff-minimap--row->pos cur-row) 2)))
               (if diff-minimap--cursor-overlay
                   (move-overlay diff-minimap--cursor-overlay
                                 (diff-minimap--row->pos cur-row)
                                 (min cursor-end (diff-minimap--row->pos (1+ cur-row)))
                                 mm-buf)
                 (setq diff-minimap--cursor-overlay
                       (make-overlay (diff-minimap--row->pos cur-row)
                                     (min cursor-end (diff-minimap--row->pos (1+ cur-row)))
                                     mm-buf))
                 (overlay-put diff-minimap--cursor-overlay 'diff-minimap-overlay t))
               (overlay-put diff-minimap--cursor-overlay 'face
                            `(:background ,diff-minimap--cur-bg))
               (overlay-put diff-minimap--cursor-overlay 'priority 10))))))))

(defun diff-minimap--physical-to-virtual-A (phys-A ediff-ctrl)
  "Convert physical line in Buffer A to a virtual aligned line for the dual minimap."
  (let ((v-line phys-A))
    (with-current-buffer ediff-ctrl
      (if (and (boundp 'ediff-number-of-differences) (numberp ediff-number-of-differences))
          (dotimes (i ediff-number-of-differences)
            (let ((ov-A (ediff-get-diff-overlay i 'A))
                  (ov-B (ediff-get-diff-overlay i 'B)))
              (when (and ov-A ov-B)
                (let* ((st-A (overlay-start ov-A)) (en-A (overlay-end ov-A))
                       (st-B (overlay-start ov-B)) (en-B (overlay-end ov-B))
                       (buf-A (overlay-buffer ov-A)) (buf-B (overlay-buffer ov-B)))
                  (when (and st-A en-A st-B en-B buf-A buf-B)
                    (let* ((sl-A (with-current-buffer buf-A (line-number-at-pos st-A)))
                           (el-A (with-current-buffer buf-A (if (= st-A en-A) sl-A (line-number-at-pos (max st-A (1- en-A))))))
                           (sl-B (with-current-buffer buf-B (line-number-at-pos st-B)))
                           (el-B (with-current-buffer buf-B (if (= st-B en-B) sl-B (line-number-at-pos (max st-B (1- en-B))))))
                           (len-A (if (= st-A en-A) 0 (1+ (- el-A sl-A))))
                           (len-B (if (= st-B en-B) 0 (1+ (- el-B sl-B)))))
                      (when (< sl-A phys-A)
                        (let ((diff-gap (- len-B len-A)))
                          (when (> diff-gap 0)
                            (cl-incf v-line diff-gap))))))))))))
    v-line))

(defun diff-minimap--get-line-face (buf line)
  "Get the most relevant Ediff face for physical LINE in BUF."
  (when (and buf (buffer-live-p buf) line)
    (with-current-buffer buf
      (save-excursion
        (goto-char (point-min))
        (when (zerop (forward-line (1- line)))
          (let* ((beg (line-beginning-position))
                 (end (line-end-position))
                 ;; Scan slightly past the end to catch overlays that end at bol of next line
                 (ovs (overlays-in beg (min (point-max) (1+ end))))
                 (best-face nil))
            (dolist (ov ovs)
              (let ((f (overlay-get ov 'face)))
                (when (symbolp f)
                  (let ((name (symbol-name f)))
                    (cond
                     ;; Highest priority: fine diffs
                     ((string-match-p "fine-diff" name) (setq best-face f))
                     ;; Second priority: current diff
                     ((and (not (and best-face (string-match-p "fine-diff" (symbol-name best-face))))
                           (string-match-p "current-diff" name))
                      (setq best-face f))
                     ;; Fallback: any other ediff face
                     ((and (not best-face) (string-match-p "ediff-" name))
                      (setq best-face f)))))))
            best-face))))))

(defun diff-minimap--collect-ediff-dual ()
  "Collect diff-A and diff-B directly from Ediff control buffer.
Returns a list (TOTAL-VIRT DIFF-A DIFF-B).
Each entry in DIFF-A/DIFF-B is (FACE-OR-TYPE VIRT-START VIRT-END)."
  (let ((diff-A nil) (diff-B nil)
        (v-line 1) (a-line 1) (b-line 1)
        (buf-A (bound-and-true-p ediff-buffer-A))
        (buf-B (bound-and-true-p ediff-buffer-B)))
    (when (and (boundp 'ediff-number-of-differences)
               (numberp ediff-number-of-differences))
      (dotimes (i ediff-number-of-differences)
        (let* ((ov-A (ediff-get-diff-overlay i 'A))
               (ov-B (ediff-get-diff-overlay i 'B))
               (st-A (and ov-A (overlay-start ov-A)))
               (en-A (and ov-A (overlay-end ov-A)))
               (st-B (and ov-B (overlay-start ov-B)))
               (en-B (and ov-B (overlay-end ov-B)))
               (sl-A (and st-A buf-A (with-current-buffer buf-A (line-number-at-pos st-A))))
               (el-A (and en-A buf-A (with-current-buffer buf-A (line-number-at-pos (max (or st-A 1) (1- en-A))))))
               (sl-B (and st-B buf-B (with-current-buffer buf-B (line-number-at-pos st-B))))
               (el-B (and en-B buf-B (with-current-buffer buf-B (line-number-at-pos (max (or st-B 1) (1- en-B))))))
               (len-A (if (and st-A en-A (> en-A st-A) sl-A el-A) (1+ (- el-A sl-A)) 0))
               (len-B (if (and st-B en-B (> en-B st-B) sl-B el-B) (1+ (- el-B sl-B)) 0))
               (virt-lines (max 1 (max len-A len-B))))
          ;; Advance v-line past any unchanged lines since the last diff
          (when (and sl-A (> sl-A a-line))
            (cl-incf v-line (- sl-A a-line)))
          ;; Scan each virtual line in this hunk
          (dotimes (kv virt-lines)
            (let* ((curr-v (+ v-line kv))
                   (fA (when (< kv len-A) (diff-minimap--get-line-face buf-A (+ sl-A kv))))
                   (fB (when (< kv len-B) (diff-minimap--get-line-face buf-B (+ sl-B kv)))))
              ;; Fallback if no specific face found on the line (e.g. hunk gap filling)
              (unless fA
                (setq fA (cond ((= len-A 0) 'ediff-current-diff-Ancestor)
                               (t 'ediff-current-diff-A))))
              (unless fB
                (setq fB (cond ((= len-B 0) 'ediff-current-diff-Ancestor)
                               (t 'ediff-current-diff-B))))
              ;; Group into ranges
              (if (and diff-A (eq (caar diff-A) fA) (= (nth 2 (car diff-A)) (1- curr-v)))
                  (setf (nth 2 (car diff-A)) curr-v)
                (push (list fA curr-v curr-v) diff-A))
              (if (and diff-B (eq (caar diff-B) fB) (= (nth 2 (car diff-B)) (1- curr-v)))
                  (setf (nth 2 (car diff-B)) curr-v)
                (push (list fB curr-v curr-v) diff-B))))
          (cl-incf v-line virt-lines)
          (when sl-A (setq a-line (if (> len-A 0) (1+ el-A) sl-A)))
          (when sl-B (setq b-line (if (> len-B 0) (1+ el-B) sl-B))))))
    (let* ((buf-a (and (boundp 'ediff-buffer-A) ediff-buffer-A))
           (rem-A (if buf-a
                      (max 0 (- (with-current-buffer buf-a
                                  (line-number-at-pos (point-max)))
                                a-line))
                    0))
           (tot-virt (+ v-line rem-A)))
      (list tot-virt (nreverse diff-A) (nreverse diff-B)))))


(defun diff-minimap--minimap-row-height (win)
  "Return the pixel height of one minimap row in WIN, or nil.
Measure the same row even when redisplay is pending; using displayed
line heights can otherwise change the overview scale between commands."
  (when (and win (window-live-p win))
    (with-current-buffer (window-buffer win)
      (let ((inhibit-read-only t)
            (inhibit-modification-hooks t))
        (unless (> (buffer-size) 0)
          (insert " \n"))
        (let* ((size (ignore-errors
                       (window-text-pixel-size
                        win (point-min) (min (point-max) (1+ (point-min))))))
               (height (and size (cdr size))))
          (and (numberp height) (> height 0) height))))))

(defun diff-minimap--minimap-char-width (win)
  "Return the pixel width of one minimap character in WIN, or nil.
Measure the actual tiny-font advance like
`diff-minimap--minimap-row-height', so font hinting that rounds the
scaled font wider than `diff-minimap-font-scale' is accounted for."
  (when (and win (window-live-p win))
    (with-current-buffer (window-buffer win)
      (let ((inhibit-read-only t)
            (inhibit-modification-hooks t))
        (unless (> (buffer-size) 0)
          (insert " \n"))
        (let* ((size (ignore-errors
                       (window-text-pixel-size
                        win (point-min) (min (point-max) (1+ (point-min))))))
               (width (and size (car size))))
          (and (numberp width) (> width 0) width))))))

(defun diff-minimap--minimap-geometry (win)
  "Return (ROWS HEIGHT WIDTH ROW-HEIGHT) for minimap WIN, or nil.
HEIGHT and ROW-HEIGHT are pixels; WIDTH is in frame columns.  Leave at
least one row of slack on graphical frames for small minibuffer changes."
  (when (and (window-live-p win) (> (window-body-height win t) 0))
    (let* ((height (window-body-height win t))
           (row-px (or (diff-minimap--minimap-row-height win)
                       (max 1 (ceiling (* (frame-char-height (window-frame win))
                                          diff-minimap-font-scale)))))
           (slack (if (display-graphic-p (window-frame win))
                      (max 2 row-px) 0))
           (rows (max 1 (floor (/ (max 1 (- height slack)) row-px)))))
      (list rows height (window-width win) row-px))))

(defun diff-minimap--minimap-geometry-changed-p (current previous tolerance)
  "Return non-nil if CURRENT differs materially from PREVIOUS geometry.
TOLERANCE allows small pixel-height changes without rescaling the map."
  (and current
       (or (not previous)
           (/= (nth 2 current) (nth 2 previous))
           (/= (nth 3 current) (nth 3 previous))
           (and (/= (car current) (car previous))
                (> (abs (- (nth 1 current) (nth 1 previous))) tolerance)))))

(defun diff-minimap--render (&optional window)
  "Render the full minimap content with diff colours only.
Viewport and cursor highlights are applied as overlays by
`diff-minimap--update-viewport'.  Optional WINDOW is the minimap
window to use when it has just been created and is not yet
registered with `get-buffer-window'."
  (diff-minimap--cache-faces)
  (let* ((mm-buf (get-buffer-create diff-minimap--buffer-name))
         (ediff-active (and diff-minimap--ediff-control-buffer
                            (buffer-live-p diff-minimap--ediff-control-buffer)))
         ;; During Ediff, always use buffer-A as the reference buffer
         (this-buf (if ediff-active
                      (with-current-buffer diff-minimap--ediff-control-buffer
                        (or (bound-and-true-p ediff-buffer-A) (current-buffer)))
                    (current-buffer))))
    (when (and (diff-minimap--backend-available-p)
               (get-buffer-window mm-buf 0))
      (let* ((a-buf (and ediff-active (with-current-buffer diff-minimap--ediff-control-buffer (bound-and-true-p ediff-buffer-A))))
             (b-buf (and ediff-active (with-current-buffer diff-minimap--ediff-control-buffer (bound-and-true-p ediff-buffer-B))))
             (dual-col (and a-buf (buffer-live-p a-buf) b-buf (buffer-live-p b-buf)))
             ;; NEVER fall back to VC/git when Ediff is active
             (diff-data (unless (or dual-col ediff-active)
                          (with-current-buffer this-buf
                            (diff-minimap--collect-diff-data))))
             (ediff-dual (when dual-col
                           (with-current-buffer diff-minimap--ediff-control-buffer
                             (diff-minimap--collect-ediff-dual))))
             (line-ranges
              (unless dual-col
                (with-current-buffer this-buf
                  (if (and diff-minimap--collapsed
                           diff-minimap--collapsed-ranges)
                      diff-minimap--collapsed-ranges
                    (list (cons 1 (diff-minimap--buffer-lines)))))))
             (deletions
              (unless (or dual-col ediff-active)
                (diff-minimap--display-deletions
                 line-ranges
                 (with-current-buffer this-buf diff-minimap--deletion-markers))))
             (total (if dual-col
                        (nth 0 ediff-dual)
                      (diff-minimap--display-line-total line-ranges deletions)))
             (diff-A (when dual-col (nth 1 ediff-dual)))
             (diff-B (when dual-col (nth 2 ediff-dual)))
             (src-win (if dual-col (get-buffer-window a-buf 0) (get-buffer-window this-buf 0)))
             (mm-win (or window (get-buffer-window mm-buf 0)))
             (actual-width (let ((base-w (if mm-win (window-width mm-win) diff-minimap-width))
                                 (char-w (and mm-win (diff-minimap--minimap-char-width mm-win)))
                                 (px-w (and mm-win (window-body-width mm-win t))))
                             ;; Prefer the measured pixel width: `window-width'
                             ;; counts whole frame columns and can leave a few
                             ;; pixels of the minimap row unpainted, which puts
                             ;; the right rail short of the top/bottom borders.
                             (cond
                              ((and px-w char-w (> char-w 0))
                               (max 1 (ceiling (/ (float px-w) char-w))))
                              ((and (numberp diff-minimap-font-scale)
                                    (> diff-minimap-font-scale 0))
                               (ceiling (/ (float base-w) diff-minimap-font-scale)))
                              (t base-w))))
             (geometry (diff-minimap--minimap-geometry mm-win))
             (nrows (or (car geometry)
                        (let ((row-px (max 1 (ceiling (* (frame-char-height)
                                                          diff-minimap-font-scale)))))
                          (max 1 (floor (/ (window-body-height
                                            (or src-win (selected-window)) t)
                                           row-px))))))
             (scale (/ (float total) nrows))
             (deletion-blocks
              (unless dual-col
                (diff-minimap--deletion-block-ranges
                 deletions scale nrows)))
             (row-source-override (make-vector nrows nil))
             (row-diff (make-vector nrows nil))
             (row-diff-A (when dual-col (make-vector nrows nil)))
             (row-diff-B (when dual-col (make-vector nrows nil))))
        (setq diff-minimap--last-nrows nrows
              diff-minimap--last-geometry geometry
              diff-minimap--last-themes (and (boundp 'custom-enabled-themes)
                                              custom-enabled-themes))
        (if dual-col
            (progn
              (dolist (change diff-A)
                (let* ((ty (car change)) (sl (nth 1 change)) (el (nth 2 change))
                       (rows (diff-minimap--visible-range-rows
                              sl el scale nrows)))
                  (cl-loop for r from (car rows) to (cdr rows)
                           do (aset row-diff-A r ty))))
              (dolist (change diff-B)
                (let* ((ty (car change)) (sl (nth 1 change)) (el (nth 2 change))
                       (rows (diff-minimap--visible-range-rows
                              sl el scale nrows)))
                  (cl-loop for r from (car rows) to (cdr rows)
                           do (aset row-diff-B r ty)))))
          (with-current-buffer this-buf
            (setq diff-minimap--last-tick (buffer-chars-modified-tick)
                  diff-minimap--last-visible-ranges line-ranges
                  diff-minimap--last-display-deletions deletions)
            (dolist (change diff-data)
              ;; A pure deletion with a marker occupies its virtual lines,
              ;; not the surviving source line at the insertion point.
              (unless (and (eq (car change) 'removed)
                           (cl-some (lambda (deletion)
                                      (<= (nth 1 change) (nth 2 deletion)
                                          (max (nth 1 change) (nth 2 change))))
                                    deletions))
                (let* ((ty (car change))
                       (sl (diff-minimap--line-to-display
                            (nth 1 change) line-ranges deletions))
                       (el (diff-minimap--line-to-display
                            (nth 2 change) line-ranges deletions))
                       (rows (diff-minimap--visible-range-rows
                              sl el scale nrows)))
                  (cl-loop for r from (car rows) to (cdr rows)
                           do (aset row-diff r ty)))))
            (dolist (block deletion-blocks)
              (cl-loop for row from (nth 0 block) to (nth 1 block)
                       do (aset row-source-override row (nth 2 block))))
            (diff-minimap--fringe-update diff-data)))
        (let* ((fbg (lambda (f attr d)
                      (if (facep f)
                          (let ((v (face-attribute f attr nil t)))
                            (if (or (not v) (eq v 'unspecified) (not (stringp v))) d v))
                        d)))
               (diff-hl-palette (diff-minimap--diff-hl-palette-p))
               (resolved-faces (make-hash-table :test 'eq))
               (nrm-face `(:background ,diff-minimap--norm-bg :extend t))
               (ins-face `(:background ,diff-minimap--ins-bg :extend t))
               (chg-face `(:background ,diff-minimap--chg-bg :extend t))
               (del-face `(:background ,diff-minimap--del-bg :extend t))
               ;; Helper to resolve arbitrary face symbols to text properties
               (resolve (lambda (ty fallback)
                          (if (facep ty)
                              (or (gethash ty resolved-faces)
                                  (puthash ty `(:background ,(funcall fbg ty :background (plist-get fallback :background)) :extend t) resolved-faces))
                            fallback))))
          (with-current-buffer mm-buf
            (let ((inhibit-read-only t))
              (erase-buffer)
              (diff-minimap--clear-overlays)
              (dotimes (i nrows)
                (let* ((vline (1+ (floor (* i scale))))
                       (sline (cond
                               (dual-col vline)
                               ((aref row-source-override i))
                               (t (diff-minimap--display-to-line
                                   vline line-ranges deletions)))))
                  (insert
                   (propertize " " 'face nrm-face
                               'source-line sline 'source-buf this-buf)
                   (propertize (make-string (max 0 (1- actual-width)) ?\s)
                               'face nrm-face
                               'source-line sline 'source-buf this-buf)
                   (propertize "\n" 'face nrm-face))))
              ;; Diff colour overlays
              (dotimes (i nrows)
                (if dual-col
                    (let ((dtypeA (aref row-diff-A i))
                          (dtypeB (aref row-diff-B i))
                          (wA (ceiling (/ actual-width 2.0)))
                          (pos (diff-minimap--row->pos i)))
                      (when dtypeA
                        (let* ((f (funcall resolve dtypeA chg-face))
                               (ov (make-overlay pos (+ pos wA) mm-buf)))
                          (overlay-put ov 'face f)
                          (overlay-put ov 'priority 3)
                          (overlay-put ov 'diff-minimap-overlay t)))
                      (when dtypeB
                        (let* ((f (funcall resolve dtypeB ins-face))
                               (ov (make-overlay (+ pos wA) (+ pos actual-width) mm-buf)))
                          (overlay-put ov 'face f)
                          (overlay-put ov 'priority 3)
                          (overlay-put ov 'diff-minimap-overlay t))))
                  (let* ((dtype (aref row-diff i))
                         (deleted (aref row-source-override i))
                         ;; `vc-diff' shows replacement lines with the added
                         ;; face, so modified rows use the same colour as
                         ;; pure additions.  With diff-hl, changed rows have
                         ;; their own colour and must match its fringe.
                         (added (memq dtype '(added changed)))
                         (add-face (if (and diff-hl-palette
                                            (eq dtype 'changed))
                                       chg-face
                                     ins-face))
                         (pos (diff-minimap--row->pos i))
                         (end (diff-minimap--row->pos (1+ i))))
                    (when (or deleted dtype)
                      (let ((ov (make-overlay pos end mm-buf)))
                        (overlay-put ov 'face
                                     (if (or deleted (eq dtype 'removed))
                                         del-face add-face))
                        (overlay-put ov 'priority 3)
                        (overlay-put ov 'diff-minimap-overlay t)))
                    ;; At low resolutions the last deleted line and the
                    ;; first added line can share a row.  Show both colours
                    ;; instead of letting the deletion hide the addition.
                    (when (and deleted added (> actual-width 1))
                      (let ((ov (make-overlay (+ pos (max 1 (/ actual-width 2)))
                                              end mm-buf)))
                        (overlay-put ov 'face add-face)
                        (overlay-put ov 'priority 4)
                        (overlay-put ov 'diff-minimap-overlay t))))))))
            ;; Recreate viewport/cursor overlays from source buffer context
            (diff-minimap--update-viewport)
            ;; Inserting rows moves point; keep the whole overview in view
            ;; instead of letting the nonselected sidebar scroll after it.
            (with-current-buffer mm-buf
              (goto-char (point-min))
              (diff-minimap--pin-window mm-win)))))))

(defun diff-minimap--post-command ()
  "Global post-command hook for enabled buffers.
Update the sidebar for the selected buffer when that buffer has
`diff-minimap-mode' enabled.  A buffer without the mode hides the
sidebar so it never shows another file's minimap."
  ;; Ediff hides inline hunks while its own windows are visible.  Restore
  ;; them as soon as the user leaves the Ediff windows (for example with
  ;; `tab-bar-history-back'), and hide them again when returning.
  (when diff-minimap--inline-suspended
    (diff-minimap--restore-suspended-inline-hunks))
  (let ((ediff-visible (diff-minimap--ediff-session-visible-p)))
    (when (and ediff-visible
               (or (not diff-minimap--ediff-visible)
                   (memq (current-buffer)
                         (diff-minimap--ediff-session-buffers))))
      (diff-minimap--suspend-ediff-inline-hunks))
    (setq diff-minimap--ediff-visible ediff-visible))
  (let* ((mm-buf (get-buffer diff-minimap--buffer-name))
         (ediff-session (and diff-minimap--ediff-control-buffer
                             (buffer-live-p diff-minimap--ediff-control-buffer)))
         (ediff-buf (and ediff-session
                         (or (eq (current-buffer) diff-minimap--ediff-control-buffer)
                             (memq (current-buffer)
                                   (diff-minimap--ediff-session-buffers)))))
         (enabled (or (bound-and-true-p diff-minimap-mode)
                      (and ediff-buf
                           (cl-some (lambda (b)
                                      (buffer-local-value 'diff-minimap-mode b))
                                    (diff-minimap--ediff-session-buffers)))))
         (intended (or diff-minimap--sidebar-intended ediff-buf))
         (buf (current-buffer)))
    (unless (or (eq buf mm-buf)
                (minibufferp buf))
      (cond
       ((not enabled)
        (when (and mm-buf (get-buffer-window mm-buf 0))
          (diff-minimap--close-sidebar))
        (setq diff-minimap--last-buffer nil))
       ((not intended)
        (when (and mm-buf (get-buffer-window mm-buf 0))
          (diff-minimap--close-sidebar))
        (setq diff-minimap--last-buffer nil))
       (t
        (when ediff-buf
          (setq buf diff-minimap--ediff-control-buffer))
        (unless (eq buf diff-minimap--last-buffer)
          (setq diff-minimap--last-buffer buf)
          (cond
           ((with-current-buffer buf
              (diff-minimap--current-buffer-has-changes-p))
            (if (and mm-buf (get-buffer-window mm-buf 0))
                (diff-minimap--render)
              (diff-minimap--open-sidebar))
            (run-with-timer
             0.2 nil
             (lambda ()
               (when (and (buffer-live-p buf)
                          (eq diff-minimap--last-buffer buf)
                          (get-buffer-window diff-minimap--buffer-name 0))
                 (with-current-buffer buf
                   (diff-minimap--render))))))
           (t
            (diff-minimap--remove-hunk-overlays)
            (diff-minimap--clear-hidden-hunks)
            (diff-minimap--fringe-clear)
            (when (and mm-buf (get-buffer-window mm-buf 0))
              (diff-minimap--close-sidebar)))))
        (when (and mm-buf
                   (get-buffer-window mm-buf 0)
                   (diff-minimap--backend-available-p)
                   (eq buf diff-minimap--last-buffer))
          (let* ((tick (with-current-buffer buf
                         (buffer-chars-modified-tick)))
                 (mm-win (get-buffer-window mm-buf 0))
                 (geometry (diff-minimap--minimap-geometry mm-win))
                 (tolerance (if (and mm-win (display-graphic-p (window-frame mm-win)))
                                (max 2 (or (nth 3 diff-minimap--last-geometry) 1))
                              0))
                 (cur-themes (and (boundp 'custom-enabled-themes)
                                  custom-enabled-themes))
                 (needs-full (or (not (eq tick diff-minimap--last-tick))
                                 (diff-minimap--minimap-geometry-changed-p
                                  geometry diff-minimap--last-geometry tolerance)
                                 (not (equal cur-themes
                                             diff-minimap--last-themes))))
                 (live-pending (and diff-minimap-live-diff
                                    (with-current-buffer buf
                                      (and (buffer-modified-p)
                                           (timerp diff-minimap--live-diff-timer))))))
            (if (and needs-full (not live-pending))
                (diff-minimap--render)
              (diff-minimap--update-viewport)))))))))

(defun diff-minimap--after-save ()
  "Force a re-render after save when this buffer owns the sidebar."
  (let ((buf (current-buffer)))
    (run-with-idle-timer
     0.05 nil
     (lambda ()
       (when (and (buffer-live-p buf)
                  (with-current-buffer buf
                    (bound-and-true-p diff-minimap-mode))
                  (eq buf diff-minimap--last-buffer)
                  (get-buffer-window diff-minimap--buffer-name 0))
         (with-current-buffer buf
           (diff-minimap--render)))))))

(defun diff-minimap--event-source (event)
  "Return (LINE . BUF) for the minimap row under EVENT, or nil.
Reads the `source-line'/`source-buf' text properties from the minimap
buffer at the EVENT position — explicitly from that buffer, not the
current one, since mouse commands run with the source buffer current.
Falls back to the row's first column for clicks landing on the trailing
newline, which carries no properties."
  (let* ((pos (event-start event))
         (win (posn-window pos))
         (pt (posn-point pos)))
    (when (and pt (windowp win))
      (let* ((mmbuf (window-buffer win))
             (bol (with-current-buffer mmbuf
                    (save-excursion (goto-char pt) (line-beginning-position))))
             (line (or (get-text-property pt 'source-line mmbuf)
                       (get-text-property bol 'source-line mmbuf)))
             (buf (or (get-text-property pt 'source-buf mmbuf)
                      (get-text-property bol 'source-buf mmbuf))))
        (when (and line buf (buffer-live-p buf))
          (cons line buf))))))

(defun diff-minimap--scroll-source-to-event (event)
  "Scroll the source buffer so the row under EVENT maps to the window top.
Moves the source window to the line decoded from EVENT and refreshes the
viewport indicator so it tracks live.  Returns non-nil when a scroll
happened."
  (let* ((info (diff-minimap--event-source event))
         (line (car info))
         (buf (cdr info))
         (win (and buf (get-buffer-window buf 0))))
    (when (window-live-p win)
      (with-selected-window win
        (goto-char (point-min))
        (forward-line (1- line))
        (diff-minimap--focus-source-line line t)
        (diff-minimap--update-viewport))
      t)))

(defun diff-minimap--click-handler (event)
  "Handle mouse click: scroll source to the line under EVENT."
  (interactive "e")
  (diff-minimap--scroll-source-to-event event))

(defun diff-minimap--drag-handler (event)
  "Scroll the source buffer while dragging mouse-1 within the minimap.
The grabbed row scrolls the original buffer immediately, then following
the pointer up or down scrubs the source view to track the row beneath
it until the button is released."
  (interactive "e")
  (diff-minimap--scroll-source-to-event event)
  (track-mouse
    (let ((ev (read-event)))
      (while (mouse-movement-p ev)
        (diff-minimap--scroll-source-to-event ev)
        (setq ev (read-event))))))

(defun diff-minimap--scroll-source-window (lines)
  "Scroll the source window by LINES (negative scrolls up) and refresh viewport."
  (when (and diff-minimap--last-buffer
             (buffer-live-p diff-minimap--last-buffer))
    (let ((win (get-buffer-window diff-minimap--last-buffer 0)))
      (when (window-live-p win)
        (with-selected-window win
          (condition-case nil
              (scroll-up lines)
            ((beginning-of-buffer end-of-buffer) nil))
          (diff-minimap--update-viewport))))))

(defun diff-minimap-mouse-wheel-down (_event)
  "Scroll the source buffer forward a notch from the minimap."
  (interactive "e")
  (diff-minimap--scroll-source-window diff-minimap-wheel-scroll-lines))

(defun diff-minimap-mouse-wheel-up (_event)
  "Scroll the source buffer backward a notch from the minimap."
  (interactive "e")
  (diff-minimap--scroll-source-window (- diff-minimap-wheel-scroll-lines)))

(defun diff-minimap--click-show-hunk (event)
  "Handle right-click: jump to source and preview the diff hunk."
  (interactive "e")
  (let* ((info (diff-minimap--event-source event))
         (line (car info))
         (buf (cdr info))
         (win (and buf (get-buffer-window buf 0))))
    (when (window-live-p win)
      (with-selected-window win
        (goto-char (point-min))
        (forward-line (1- line))
        (when diff-minimap-reveal-hidden-content
          (diff-minimap--reveal-hidden-line line))
        (diff-minimap-show-hunk)
        (diff-minimap--focus-source-line line t)))))

(defun diff-minimap--hunk-last-line (start count)
  "Return the last new-file line in a hunk starting at START with COUNT lines.
A zero-length hunk covers the insertion point after START."
  (if (zerop count)
      (1+ start)
    (+ start (1- count))))

(defun diff-minimap--extract-hunk-from-patch (patch target-line)
  "Extract from unified diff PATCH the hunk covering TARGET-LINE.
Returns the hunk text as a string, or nil if not found."
  (catch 'done
    (let ((lines (split-string patch "\n"))
          (result nil)
          (hunk-start nil)
          (hunk-count nil))
      (dolist (line lines)
        (cond
         ((string-match
           "^@@ -\\([0-9]+\\)\\(?:,\\([0-9]+\\)\\)? \\+\\([0-9]+\\)\\(?:,\\([0-9]+\\)\\)? @@"
           line)
          (when hunk-start
            (when (<= hunk-start target-line
                      (diff-minimap--hunk-last-line hunk-start hunk-count))
              (throw 'done (string-join (nreverse result) "\n"))))
          (setq hunk-start (string-to-number (match-string 3 line))
                hunk-count (if (match-string 4 line)
                               (string-to-number (match-string 4 line))
                             1)
                result (list line)))
         (hunk-start
          (push line result))))
      (when hunk-start
        (when (<= hunk-start target-line
                  (diff-minimap--hunk-last-line hunk-start hunk-count))
          (string-join (nreverse result) "\n"))))))

(defun diff-minimap--extract-sub-hunk (hunk-text target-line)
  "From unified diff HUNK-TEXT, extract only the changes (+) and deletions (-)
containing or nearest to TARGET-LINE (new-file line number).
Context lines (starting with ' ') are strictly excluded.  No-newline
markers are kept with their change group so reverting can reproduce a
missing final newline."
  (let* ((lines (split-string hunk-text "\n"))
         (header (car lines))
         (body (cdr lines))
         (new-line 0)
         (groups nil)
         (cur-lines nil)
         (cur-start nil))
    (when (and header (string-match "^@@ -\\([0-9]+\\),?\\([0-9]*\\) \\+\\([0-9]+\\),?\\([0-9]*\\) @@" header))
      (setq new-line (string-to-number (match-string 3 header)))
      (dolist (line body)
        (let ((char (and (> (length line) 0) (substring line 0 1))))
          (cond
           ((string= char " ")
            ;; Context line: end current group and increment tracking
            (when cur-lines
              (push (list cur-start (max cur-start (1- new-line)) (nreverse cur-lines)) groups)
              (setq cur-lines nil cur-start nil))
            (cl-incf new-line))
           ((string= char "-")
            ;; Deletion: belongs to a group, does not increment new-line
            (unless cur-start (setq cur-start new-line))
            (push line cur-lines))
           ((string= char "+")
            ;; Insertion: belongs to a group, increments new-line
            (unless cur-start (setq cur-start new-line))
            (push line cur-lines)
            (cl-incf new-line))
           ((string= char "\\")
            ;; No-newline marker: keep it with the group it belongs to.
            (when cur-lines
              (push line cur-lines)))
           (t nil))))
      ;; Capture last group
      (when cur-lines
        (push (list cur-start (max cur-start (1- new-line)) (nreverse cur-lines)) groups))
      (setq groups (nreverse groups))
      ;; Find the group containing or nearest to target-line
      (let ((selected
             (or (cl-find-if (lambda (g) (<= (nth 0 g) target-line (nth 1 g))) groups)
                 (cl-find-if (lambda (g) (= (nth 0 g) target-line)) groups))))
        (if selected
            (string-join (cons header (nth 2 selected)) "\n")
          ;; Fallback: show all diff lines if no specific group matched
          (let ((diff-lines
                 (cl-remove-if-not
                  (lambda (l)
                    (and (> (length l) 0)
                         (memq (aref l 0) '(?- ?+ ?\\))))
                  body)))
            (string-join (cons header diff-lines) "\n")))))))

(defun diff-minimap--parse-inline-hunk (narrowed)
  "Return (OLD-LINES NEW-START NEW-COUNT OLD-NO-NEWLINE NEW-LINES).
NARROWED is a unified diff sub-hunk as returned by
`diff-minimap--extract-sub-hunk' — a header followed only by
removed and added lines.  OLD-NO-NEWLINE is non-nil when the removed
text ended without a final newline (a no-newline marker follows a
removed line).  NEW-LINES contains the added lines without their `+'
prefix."
  (let ((lines (split-string narrowed "\n" t))
        (old-lines nil)
        (new-lines nil)
        (new-start 1)
        (new-count 1)
        (last-prefix nil)
        (old-no-newline nil))
    (when (and lines
               (string-match
                "^@@ -[0-9]+\\(?:,[0-9]+\\)? \\+\\([0-9]+\\)\\(?:,\\([0-9]+\\)\\)? @@"
                (car lines)))
      (setq new-start (string-to-number (match-string 1 (car lines)))
            new-count (if (match-string 2 (car lines))
                          (string-to-number (match-string 2 (car lines)))
                        1)))
    (dolist (line (cdr lines))
      (when (> (length line) 0)
        (let ((prefix (aref line 0)))
          (cond
           ((eq prefix ?\\)
            (when (eq last-prefix ?-)
              (setq old-no-newline t)))
           (t
            (setq last-prefix prefix)
            (when (eq prefix ?-)
              (push (substring line 1) old-lines))
            (when (eq prefix ?+)
              (push (substring line 1) new-lines)))))))
    (list (nreverse old-lines) new-start new-count old-no-newline
          (nreverse new-lines))))

(defun diff-minimap--refine-inline-lines (old-lines new-lines)
  "Return word-level refinements for OLD-LINES and NEW-LINES.
The value is (OLD-TEXT . NEW-RANGES), where OLD-TEXT is the removed
text with `diff-minimap-inline-word-removed' applied to changed
characters and NEW-RANGES lists (START . END) character offsets into
the concatenated new lines.  Return nil when refinement is disabled,
unnecessary, too large, or unavailable."
  (when (and diff-minimap-inline-word-diff
             old-lines
             new-lines
             (not (equal old-lines new-lines)))
    (require 'smerge-mode)
    (let* ((old-text (mapconcat #'identity old-lines "\n"))
           (new-text (mapconcat #'identity new-lines "\n"))
           (total (+ (length old-text) (length new-text))))
      (when (or (null diff-refine-threshold)
                (<= total diff-refine-threshold))
        (let ((old-buffer (generate-new-buffer " *diff-minimap-refine-old*"))
              (new-buffer (generate-new-buffer " *diff-minimap-refine-new*"))
              (result nil))
          (unwind-protect
              (progn
                (with-current-buffer old-buffer (insert old-text))
                (with-current-buffer new-buffer (insert new-text))
                (let ((old-start (with-current-buffer old-buffer
                                   (copy-marker (point-min))))
                      (old-end (with-current-buffer old-buffer
                                 (copy-marker (point-max))))
                      (new-start (with-current-buffer new-buffer
                                   (copy-marker (point-min))))
                      (new-end (with-current-buffer new-buffer
                                 (copy-marker (point-max)))))
                  (when (ignore-errors
                          (with-current-buffer old-buffer
                            (smerge-refine-regions
                             old-start old-end new-start new-end nil nil
                             '((face . diff-minimap-inline-word-removed))
                             '((face . diff-minimap-inline-word-added))))
                          t)
                    (let ((old-refined
                           (with-current-buffer old-buffer
                             (buffer-substring (point-min) (point-max))))
                          (new-ranges nil))
                      (with-current-buffer old-buffer
                        (dolist (ov (overlays-in (point-min) (point-max)))
                          (when-let* ((face (overlay-get ov 'face)))
                            (add-face-text-property
                             (- (overlay-start ov) (point-min))
                             (- (overlay-end ov) (point-min))
                             face nil old-refined))))
                      (with-current-buffer new-buffer
                        (dolist (ov (overlays-in (point-min) (point-max)))
                          (when (overlay-get ov 'face)
                            (push (cons (- (overlay-start ov) (point-min))
                                        (- (overlay-end ov) (point-min)))
                                  new-ranges))))
                      (setq result (cons old-refined
                                         (nreverse new-ranges)))))))
            (when (buffer-live-p old-buffer) (kill-buffer old-buffer))
            (when (buffer-live-p new-buffer) (kill-buffer new-buffer)))
          result)))))

(defun diff-minimap--change-region-at-line (line &optional full-patch)
  "Return the diff change region at LINE in the current buffer.
The value has the form returned by `diff-minimap--parse-inline-hunk',
or nil when LINE is not part of a diff change.  FULL-PATCH, when
non-nil, is a unified diff to use instead of running git again."
  (when-let* ((file (buffer-file-name))
              (patch (or full-patch (diff-minimap--current-patch file)))
              (hunk (diff-minimap--extract-hunk-from-patch patch line))
              (narrowed (diff-minimap--extract-sub-hunk hunk line)))
    (diff-minimap--parse-inline-hunk narrowed)))

(defun diff-minimap--revert-change-region (region)
  "Restore the original text of the diff change described by REGION.
REGION is a value returned by `diff-minimap--change-region-at-line'.
The buffer is modified but not saved; undo restores the reverted text."
  (let* ((old-lines (nth 0 region))
         (new-start (nth 1 region))
         (new-count (nth 2 region))
         (old-no-newline (nth 3 region))
         (start-line (max 1 (if (zerop new-count)
                                (1+ new-start)
                              new-start)))
         (text (and old-lines (mapconcat #'identity old-lines "\n"))))
    (save-excursion
      (goto-char (point-min))
      (forward-line (1- start-line))
      (let ((beg (point))
            (end (if (> new-count 0)
                     (progn (forward-line new-count) (point))
                   (point))))
        (when text
          ;; Lines in the middle of a file end with a newline.  Only the
          ;; final line of the original file may lack one.
          (unless old-no-newline
            (setq text (concat text "\n")))
          ;; Inserting whole lines at an unterminated final line needs a
          ;; separator before the restored text.
          (when (and (zerop new-count) (not (bolp)))
            (setq text (concat "\n" text))))
        (delete-region beg end)
        (when text (insert text))
        t))))

(defun diff-minimap--delete-hunk-overlay (ov)
  "Delete inline hunk overlay OV and release its saved marker."
  (when (eq ov (car-safe diff-minimap--suspended-jump-preview))
    (setq diff-minimap--suspended-jump-preview nil)
    (remove-hook 'post-command-hook #'diff-minimap--maybe-restore-jump-preview t))
  (let ((deletion (overlay-get ov 'diff-minimap-deletion-overlay)))
    (when (overlayp deletion)
      (delete-overlay deletion)))
  (dolist (word-ov (overlay-get ov 'diff-minimap-word-overlays))
    (when (overlayp word-ov)
      (delete-overlay word-ov)))
  (when-let* ((marker (overlay-get ov 'diff-minimap-hunk-marker)))
    (when (markerp marker)
      (set-marker marker nil)))
  (delete-overlay ov))

(defun diff-minimap--remove-hunk-overlays ()
  "Remove all inline diff hunk overlays from the current buffer."
  (dolist (ov (overlays-in (point-min) (point-max)))
    (when (overlay-get ov 'diff-minimap-hunk)
      (diff-minimap--delete-hunk-overlay ov))))

(defun diff-minimap--show-hunk-overlay (hunk target-line &optional full-patch)
  "Create an editable inline overlay for HUNK at TARGET-LINE.
HUNK is a list (TYPE START END).  Removed lines are rendered as
read-only virtual text above the hunk; the added/changed lines stay
in the buffer as ordinary editable text and are highlighted.  Changed
line groups are refined at word level when
`diff-minimap-inline-word-diff' is non-nil.  FULL-PATCH, when non-nil,
is a precomputed unified diff to use instead of running git again.
Return the overlay, or nil when no patch could be produced — e.g. the
buffer visits no file, or git produced no diff for the hunk (the
inline diff is git-only)."
  (when-let* ((file (buffer-file-name))
              (start (nth 1 hunk)))
    (let* ((full-patch (or full-patch (diff-minimap--current-patch file)))
           (patch (and full-patch
                       (diff-minimap--extract-hunk-from-patch full-patch start)))
           (narrowed (and patch
                          (diff-minimap--extract-sub-hunk patch target-line))))
      (when narrowed
        (diff-minimap--unhide-hunk hunk)
        (let* ((parsed (diff-minimap--parse-inline-hunk narrowed))
               (old-lines (nth 0 parsed))
               (new-start (nth 1 parsed))
               (new-count (nth 2 parsed))
               (new-lines (nth 4 parsed))
               (refinements (diff-minimap--refine-inline-lines
                             old-lines new-lines))
               (old-display (if refinements
                                (car refinements)
                              (and old-lines
                                   (mapconcat #'identity old-lines "\n"))))
               (new-ranges (cdr refinements))
               (start-line (max 1 (if (zerop new-count)
                                      (1+ new-start)
                                    new-start))))
          (save-excursion
            (goto-char (point-min))
            (forward-line (1- start-line))
            (let* ((ov-start (point))
                   (ov-end (if (> new-count 0)
                               (progn (forward-line new-count) (point))
                             ov-start))
                   (ov (make-overlay ov-start ov-end))
                   (hunk-marker (save-excursion
                                  (goto-char (point-min))
                                  (forward-line (1- (max 1 start)))
                                  (copy-marker (point)))))
              (overlay-put ov 'diff-minimap-hunk t)
              (overlay-put ov 'diff-minimap-hunk-marker hunk-marker)
              (when old-lines
                (overlay-put ov 'before-string
                             (mapconcat
                              (lambda (line)
                                (let ((text (concat "-" line "\n")))
                                  (add-face-text-property
                                   0 (length text)
                                   'diff-minimap--inline-removed-face t text)
                                  text))
                              (split-string old-display "\n")
                              "")))
              (when (> new-count 0)
                ;; `vc-diff' uses `diff-added' for every "+" line, including
                ;; replacement lines in a modified hunk.
                (overlay-put ov 'face 'diff-minimap--inline-added-face))
              (overlay-put ov 'priority 100)
              (when new-ranges
                (let (word-overlays)
                  (dolist (range new-ranges)
                    (let ((beg (+ ov-start (car range)))
                          (end (min ov-end (+ ov-start (cdr range)))))
                      (when (< beg end)
                        (let ((word-ov (make-overlay beg end)))
                          (overlay-put word-ov 'diff-minimap-inline-word t)
                          (overlay-put word-ov 'face
                                       'diff-minimap-inline-word-added)
                          (overlay-put word-ov 'priority 110)
                          (overlay-put word-ov 'evaporate t)
                          (push word-ov word-overlays)))))
                  (overlay-put ov 'diff-minimap-word-overlays word-overlays)))
              (diff-minimap--anchor-hunk-deletion ov)
              ov)))))))

(defun diff-minimap--hunk-overlay-at-line (line)
  "Return the inline hunk overlay whose start line is LINE."
  (cl-find-if (lambda (ov)
                (and (overlay-get ov 'diff-minimap-hunk)
                     (= (line-number-at-pos (overlay-start ov)) line)))
              (overlays-in (point-min) (point-max))))

(defun diff-minimap--hunk-overlay-at-point ()
  "Return the inline hunk overlay covering point.
Also finds zero-length deletion previews, which are not reliably
returned by `overlays-at'."
  (or (cl-find-if (lambda (ov) (overlay-get ov 'diff-minimap-hunk))
                  (overlays-at (point)))
      (diff-minimap--hunk-overlay-at-line (line-number-at-pos))))

(defun diff-minimap--hunk-removed-text (hunk)
  "Return the virtual removed text belonging to HUNK, if any."
  (or (overlay-get hunk 'diff-minimap-removed-text)
      (overlay-get hunk 'before-string)))

(defun diff-minimap--anchor-hunk-deletion (hunk)
  "Place HUNK's removed text before the preceding newline when possible.
This keeps the preview immediately above the added lines, but lets a
window start at the actual added line without redisplaying the entire
deletion first.  Return the separate deletion overlay, or nil when no
visible preceding newline exists."
  (let* ((text (diff-minimap--hunk-removed-text hunk))
         (start (overlay-start hunk))
         (deletion (overlay-get hunk 'diff-minimap-deletion-overlay)))
    (when text
      (overlay-put hunk 'diff-minimap-removed-text text))
    (when (and (overlayp deletion) (overlay-buffer deletion)
               (invisible-p (overlay-start deletion)))
      (delete-overlay deletion)
      (overlay-put hunk 'diff-minimap-deletion-overlay nil)
      (overlay-put hunk 'before-string text)
      (setq deletion nil))
    (unless (and (overlayp deletion) (overlay-buffer deletion))
      (when (and text (overlay-get hunk 'before-string)
                 (> start (point-min)) (eq (char-before start) ?\n)
                 (not (invisible-p (1- start))))
        (setq deletion (make-overlay (1- start) (1- start) nil t t))
        ;; The source newline now terminates the last virtual line.  The
        ;; leading newline keeps the preview below the preceding source line.
        (overlay-put deletion 'before-string
                     (concat "\n" (string-remove-suffix "\n" text)))
        (overlay-put deletion 'priority 100)
        (overlay-put deletion 'diff-minimap-deletion-preview t)
        (overlay-put hunk 'diff-minimap-deletion-overlay deletion)
        (overlay-put hunk 'before-string nil)))
    (and (overlayp deletion) (overlay-buffer deletion) deletion)))

(defun diff-minimap--restore-jump-preview ()
  "Restore a preview temporarily hidden to focus its source line."
  (let ((saved diff-minimap--suspended-jump-preview))
    (setq diff-minimap--suspended-jump-preview nil)
    (remove-hook 'post-command-hook #'diff-minimap--maybe-restore-jump-preview t)
    (when (and (overlayp (car-safe saved))
               (overlay-buffer (car saved))
               (not (overlay-get (car saved) 'before-string)))
      (overlay-put (car saved) 'before-string (cdr saved)))))

(defun diff-minimap--suspend-jump-preview (hunk preview)
  "Hide HUNK's PREVIEW while point remains on its source line."
  (setq diff-minimap--suspended-jump-preview (cons hunk preview))
  (overlay-put hunk 'before-string nil)
  (add-hook 'post-command-hook #'diff-minimap--maybe-restore-jump-preview nil t))

(defun diff-minimap--suspended-jump-line ()
  "Return the source line whose preview is temporarily hidden, or nil."
  (let ((hunk (car-safe diff-minimap--suspended-jump-preview)))
    (when (and (overlayp hunk) (overlay-start hunk))
      (line-number-at-pos (overlay-start hunk)))))

(defun diff-minimap--preserve-jump-preview (line)
  "Keep the refreshed preview on LINE hidden while point remains there."
  (when (and line (= line (line-number-at-pos)))
    (when-let* ((hunk (diff-minimap--hunk-overlay-at-line line))
                (preview (diff-minimap--hunk-removed-text hunk)))
      (unless (diff-minimap--anchor-hunk-deletion hunk)
        (diff-minimap--suspend-jump-preview hunk preview)))))

(defun diff-minimap--maybe-restore-jump-preview ()
  "Restore a suspended preview when point leaves or scrolls above its line."
  (let* ((hunk (car-safe diff-minimap--suspended-jump-preview))
         (start (and (overlayp hunk) (overlay-start hunk)))
         (source-line (and start (line-number-at-pos start)))
         (current-line (line-number-at-pos)))
    (when (or (not start)
              (/= current-line source-line)
              (memq this-command '(previous-line scroll-down-command
                                   beginning-of-buffer)))
      (diff-minimap--restore-jump-preview)
      ;; The restored preview can be taller than the window.  If point moved
      ;; below it, start at that real source line rather than the virtual text.
      (when (and source-line (> current-line source-line))
        (let ((window (get-buffer-window (current-buffer) 0)))
          (when window
            (set-window-start window (line-beginning-position))))))))

(defun diff-minimap--preview-screen-lines (preview window)
  "Estimate how many screen lines PREVIEW occupies in WINDOW."
  (let ((width (max 1 (window-body-width window))))
    (cl-loop for line in (split-string (string-remove-suffix "\n" preview) "\n")
             sum (if truncate-lines
                     1
                   (max 1 (ceiling (string-width line) width))))))

(defun diff-minimap--focus-source-line (line &optional at-top)
  "Focus source LINE without placing point in virtual deleted text.
When AT-TOP is non-nil, put the destination at the top of the window."
  (diff-minimap--restore-jump-preview)
  (let* ((window (selected-window))
         (hunk (diff-minimap--hunk-overlay-at-line line))
         (preview (and hunk (diff-minimap--hunk-removed-text hunk)))
         (anchored (and preview (diff-minimap--anchor-hunk-deletion hunk))))
    (when (and preview (not anchored))
      ;; At buffer start, or when another fold hides the preceding newline,
      ;; there is no earlier visible position for the virtual text.  Hide it
      ;; while point remains there so the real destination can be displayed.
      (diff-minimap--suspend-jump-preview hunk preview))
    (cond
     ((and preview
           (or at-top
               (>= (diff-minimap--preview-screen-lines preview window)
                   (max 1 (/ (window-text-height window) 2)))))
      (set-window-start window (point)))
     (at-top (recenter 0))
     (t (recenter)))))

(defun diff-minimap--hunk-hidden-p (hunk)
  "Return non-nil when HUNK was explicitly hidden by the user.
HUNK is a list (TYPE START-LINE END-LINE)."
  (let ((start (nth 1 hunk))
        (end (max (nth 1 hunk) (nth 2 hunk))))
    (cl-some (lambda (marker)
               (and (markerp marker)
                    (marker-position marker)
                    (<= start (line-number-at-pos marker) end)))
             diff-minimap--hidden-hunks)))

(defun diff-minimap--hide-hunk (hunk)
  "Record HUNK as explicitly hidden until the user shows it again."
  (unless (diff-minimap--hunk-hidden-p hunk)
    (save-excursion
      (goto-char (point-min))
      (forward-line (1- (max 1 (nth 1 hunk))))
      (push (copy-marker (point)) diff-minimap--hidden-hunks))))

(defun diff-minimap--unhide-hunk (hunk)
  "Forget an explicit hide recorded for HUNK."
  (let ((start (nth 1 hunk))
        (end (max (nth 1 hunk) (nth 2 hunk))))
    (dolist (marker diff-minimap--hidden-hunks)
      (when (and (markerp marker)
                 (marker-position marker)
                 (<= start (line-number-at-pos marker) end))
        (set-marker marker nil)))
    (setq diff-minimap--hidden-hunks
          (cl-remove-if-not (lambda (marker)
                              (and (markerp marker)
                                   (marker-position marker)))
                            diff-minimap--hidden-hunks))))

(defun diff-minimap--clear-hidden-hunks ()
  "Forget every explicit hunk hide in the current buffer."
  (dolist (marker diff-minimap--hidden-hunks)
    (when (markerp marker)
      (set-marker marker nil)))
  (setq diff-minimap--hidden-hunks nil))

(defun diff-minimap--prune-hidden-hunks (data)
  "Drop hidden-hunk markers that no longer cover a hunk in DATA."
  (let (kept)
    (dolist (marker diff-minimap--hidden-hunks)
      (if (and (markerp marker)
               (marker-position marker)
               (let ((line (line-number-at-pos marker)))
                 (cl-some (lambda (hunk)
                            (<= (nth 1 hunk) line
                                (max (nth 1 hunk) (nth 2 hunk))))
                          data)))
          (push marker kept)
        (when (markerp marker)
          (set-marker marker nil))))
    (setq diff-minimap--hidden-hunks (nreverse kept))))

(defun diff-minimap--show-all-inline-hunks (&optional data)
  "Ensure every diff hunk in the current buffer has an inline overlay.
Hunks the user explicitly hid are left hidden.  Existing inline hunks
are left alone; missing ones are added.  DATA, when non-nil, is
precomputed diff data from `diff-minimap--collect-diff-data'."
  (diff-minimap--cache-faces)
  (setq diff-minimap--inline-active t)
  (let* ((data (or data (diff-minimap--collect-diff-data)))
         (full-patch (and data
                          (buffer-file-name)
                          (diff-minimap--current-patch (buffer-file-name)))))
    (diff-minimap--prune-hidden-hunks data)
    (dolist (hunk data)
      (unless (or (diff-minimap--hunk-overlay-at-line (nth 1 hunk))
                  (diff-minimap--hunk-hidden-p hunk))
        (ignore-errors
          (diff-minimap--show-hunk-overlay hunk (nth 1 hunk) full-patch))))))

(defun diff-minimap--remove-collapse-overlays ()
  "Remove all overlays that hide collapsed unchanged regions."
  (dolist (ov diff-minimap--collapse-overlays)
    (when (overlayp ov)
      (delete-overlay ov)))
  (setq diff-minimap--collapse-overlays nil))

(defun diff-minimap--collapse-visible-ranges (data)
  "Return merged line ranges to keep visible for diff DATA.
Each range is (START . END), 1-indexed and inclusive.  Unchanged
context lines are added around every hunk according to
`diff-minimap-collapse-context-lines'."
  (let* ((last (diff-minimap--buffer-lines))
         (context (max 0 (or diff-minimap--collapse-context
                             diff-minimap-collapse-context-lines)))
         (ranges
          (sort
           (mapcar
            (lambda (hunk)
              (cons (max 1 (min last (- (nth 1 hunk) context)))
                    (min last (+ (max (nth 1 hunk) (nth 2 hunk)) context))))
            data)
           (lambda (a b) (< (car a) (car b)))))
         merged)
    (dolist (range ranges)
      (if (and merged (<= (car range) (1+ (cdr (car merged)))))
          (setcdr (car merged) (max (cdr (car merged)) (cdr range)))
        (push range merged)))
    (nreverse merged)))

(defun diff-minimap--collapse-hide-region (start end)
  "Hide unchanged lines START through END, inclusive."
  (when (<= start end)
    (save-excursion
      (goto-char (point-min))
      (forward-line (1- start))
      (let ((beg (point)))
        (goto-char (point-min))
        (forward-line end)
        (let ((finish (point)))
          (when (> finish beg)
            (let* ((count (1+ (- end start)))
                   ;; Keep the boundary newline visible, so a deletion
                   ;; preview can be anchored before the next visible line.
                   ;; The indicator uses this newline instead of adding one.
                   (boundary-newline (and (< finish (point-max))
                                          (eq (char-before finish) ?\n)))
                   (ov (make-overlay beg (if boundary-newline
                                             (1- finish) finish))))
              (overlay-put ov 'diff-minimap-collapse t)
              (overlay-put ov 'invisible t)
              (overlay-put ov 'evaporate t)
              (overlay-put ov 'after-string
                           (propertize
                            (format "… %d line%s hidden%s"
                                    count (if (= count 1) "" "s")
                                    (if boundary-newline "" "\n"))
                            'face 'diff-minimap-collapsed-face))
              (push ov diff-minimap--collapse-overlays))))))))

(defun diff-minimap--update-collapse (&optional data)
  "Recompute collapsed unchanged regions when collapsing is active.
DATA, when non-nil, is precomputed diff data."
  (when diff-minimap--collapsed
    (diff-minimap--remove-collapse-overlays)
    (let ((hunks (or data (diff-minimap--collect-diff-data))))
      (if (null hunks)
          (setq diff-minimap--collapsed nil
                diff-minimap--collapse-context nil
                diff-minimap--collapsed-ranges nil)
        (let ((previous 0)
              (last (diff-minimap--buffer-lines))
              (ranges (diff-minimap--collapse-visible-ranges hunks)))
          (setq diff-minimap--collapsed-ranges ranges)
          (dolist (range ranges)
            (when (> (car range) (1+ previous))
              (diff-minimap--collapse-hide-region
               (1+ previous) (1- (car range))))
            (setq previous (max previous (cdr range))))
          (when (< previous last)
            (diff-minimap--collapse-hide-region (1+ previous) last)))))))

(defun diff-minimap--refresh-display (&optional use-buffer-diff)
  "Recompute inline hunks and the minimap from the current buffer text.
Unlike `diff-minimap--refresh-live-diff', this does not consult
`diff-minimap-live-diff', so explicit edits such as reverting a hunk
refresh the display immediately.  When USE-BUFFER-DIFF is non-nil,
compare HEAD with the unsaved buffer text instead of the saved file,
so an explicit revert is reflected even if `diff-minimap-live-diff'
is nil."
  (let ((diff-minimap-live-diff (or use-buffer-diff diff-minimap-live-diff))
        (suspended-line (diff-minimap--suspended-jump-line)))
    (when (and diff-minimap--inline-active
               (bound-and-true-p diff-minimap-mode))
      (diff-minimap--remove-hunk-overlays)
      (diff-minimap--show-all-inline-hunks))
    (diff-minimap--update-collapse)
    (diff-minimap--preserve-jump-preview suspended-line)
    (when (and (eq (current-buffer)
                   (window-buffer (selected-window)))
               (or (null diff-minimap--last-buffer)
                   (eq (current-buffer) diff-minimap--last-buffer)))
      (cond
       ((not diff-minimap--sidebar-intended)
        (when (get-buffer-window diff-minimap--buffer-name 0)
          (diff-minimap--close-sidebar)))
       ((diff-minimap--current-buffer-has-changes-p)
        (if (get-buffer-window diff-minimap--buffer-name 0)
            (diff-minimap--render)
          (diff-minimap--open-sidebar)))
       (t
        (diff-minimap--remove-hunk-overlays)
        (diff-minimap--clear-hidden-hunks)
        (diff-minimap--fringe-clear)
        (when (get-buffer-window diff-minimap--buffer-name 0)
          (diff-minimap--close-sidebar)))))))

(defun diff-minimap--refresh-live-diff ()
  "Recompute inline hunks and the minimap from the current buffer text."
  (when (and (bound-and-true-p diff-minimap-mode)
             diff-minimap-live-diff
             (buffer-file-name)
             (not (string-prefix-p " " (buffer-name)))
             (not diff-minimap--ediff-control-buffer))
    (diff-minimap--refresh-display)))

(defun diff-minimap--after-change (&rest _)
  "Schedule a live diff refresh after the buffer text changes."
  (when (and (bound-and-true-p diff-minimap-mode)
             diff-minimap-live-diff
             (buffer-file-name)
             (not (string-prefix-p " " (buffer-name)))
             (not diff-minimap--ediff-control-buffer))
    (let ((buf (current-buffer)))
      (when (timerp diff-minimap--live-diff-timer)
        (cancel-timer diff-minimap--live-diff-timer))
      (setq diff-minimap--live-diff-timer
            (run-with-idle-timer
             diff-minimap-live-diff-delay nil
             (lambda ()
               (when (buffer-live-p buf)
                 (with-current-buffer buf
                   (setq diff-minimap--live-diff-timer nil)
                   (diff-minimap--refresh-live-diff)))))))))

(defun diff-minimap--ensure-mode ()
  "Signal a user error unless `diff-minimap-mode' is enabled here."
  (unless (bound-and-true-p diff-minimap-mode)
    (user-error "diff-minimap-mode is not enabled in this buffer")))

(defun diff-minimap-show-all-hunks ()
  "Show or hide all editable inline diff hunks in the current buffer.
Toggles: if any hunk overlays exist, remove them all and remember the
hides so navigation does not re-expand them.  Otherwise, clear every
explicit hide and show all hunks."
  (interactive)
  (diff-minimap--ensure-mode)
  (let ((ovs (cl-remove-if-not (lambda (ov) (overlay-get ov 'diff-minimap-hunk))
                               (overlays-in (point-min) (point-max)))))
    (if ovs
        (progn
          ;; Remember that every current hunk was hidden, so showing one
          ;; hunk later does not make navigation re-expand the others.
          (dolist (hunk (diff-minimap--collect-diff-data))
            (diff-minimap--hide-hunk hunk))
          (diff-minimap--remove-hunk-overlays)
          (setq diff-minimap--inline-active nil))
      (diff-minimap--clear-hidden-hunks)
      (diff-minimap--show-all-inline-hunks))))

;;;###autoload
(defun diff-minimap-toggle-collapse (&optional arg)
  "Toggle hiding unchanged lines in the current buffer.
When collapsing, keep `diff-minimap-collapse-context-lines'
unchanged lines around every hunk.  With a numeric prefix ARG, use
that many context lines for this collapse; when already collapsed,
a prefix updates the context without expanding first."
  (interactive "P")
  (diff-minimap--ensure-mode)
  (if (and diff-minimap--collapsed (null arg))
      (progn
        (diff-minimap--remove-collapse-overlays)
        (setq diff-minimap--collapsed nil
              diff-minimap--collapse-context nil
              diff-minimap--collapsed-ranges nil)
        (when (get-buffer-window diff-minimap--buffer-name 0)
          (diff-minimap--render))
        (message "Expanded unchanged regions"))
    (let* ((context (max 0 (if arg
                               (prefix-numeric-value arg)
                             (or diff-minimap--collapse-context
                                 diff-minimap-collapse-context-lines))))
           (diff-minimap-collapse-context-lines context)
           (data (diff-minimap--collect-diff-data)))
      (unless data
        (user-error "No diff hunks to collapse"))
      (setq diff-minimap--collapsed t
            diff-minimap--collapse-context (and arg context))
      (diff-minimap--update-collapse data)
      (when (get-buffer-window diff-minimap--buffer-name 0)
        (diff-minimap--render))
      (message "Collapsed unchanged regions with %d context line%s"
               context (if (= context 1) "" "s")))))

(defun diff-minimap--show-hunk-with-diff-hl ()
  "Show the hunk at point with diff-hl's hunk viewer when available.
Return non-nil when the viewer was invoked."
  (when (and (memq diff-minimap-diff-backend '(diff-hl auto))
             (not (diff-minimap--ediff-active-p))
             (bound-and-true-p diff-hl-mode)
             (or (fboundp 'diff-hl-show-hunk)
                 (require 'diff-hl-show-hunk nil t)))
    (diff-hl-show-hunk)
    t))

(defun diff-minimap-show-hunk ()
  "Show or hide the diff hunk at point as an editable inline diff.
Removed lines are read-only virtual text; added/changed lines stay in
the buffer and can be edited normally.  A hidden hunk stays hidden
during navigation until it is shown again.  Other inline hunks are
left alone; use `diff-minimap-show-all-hunks' to toggle every hunk.

In a non-git buffer with `diff-hl-mode' active, fall back to
`diff-hl-show-hunk', which displays the hunk in diff-hl's popup."
  (interactive)
  (diff-minimap--ensure-mode)
  (diff-minimap--cache-faces)
  (let* ((line (line-number-at-pos))
         ;; Find ANY hunk overlay at point (including batch-created and
         ;; zero-length deletion overlays).
         (hunk-ov (diff-minimap--hunk-overlay-at-point)))
    (if hunk-ov
        (progn
          ;; Record the hide so navigation and refreshes leave it collapsed.
          (let ((start (line-number-at-pos (overlay-start hunk-ov))))
            (diff-minimap--hide-hunk (list 'changed start start))
            ;; Remove duplicates left by older versions as well.
            (dolist (ov (overlays-in (point-min) (point-max)))
              (when (and (overlay-get ov 'diff-minimap-hunk)
                         (= (line-number-at-pos (overlay-start ov)) start))
                (diff-minimap--delete-hunk-overlay ov))))
          (unless (cl-some (lambda (ov) (overlay-get ov 'diff-minimap-hunk))
                           (overlays-in (point-min) (point-max)))
            (setq diff-minimap--inline-active nil)))
      (unless (buffer-file-name)
        (user-error "Buffer has no file"))
      (let* ((data (diff-minimap--collect-diff-data))
             (hunk (cl-find-if (lambda (h) (<= (nth 1 h) line (max (nth 1 h) (nth 2 h)))) data)))
        (unless hunk
          (user-error "No diff hunk at line %d" line))
        (if (diff-minimap--show-hunk-overlay hunk line)
            (setq diff-minimap--inline-active t)
          (unless (diff-minimap--show-hunk-with-diff-hl)
            (user-error "No diff available to show for this hunk")))))))

;;;###autoload
(defun diff-minimap-revert-hunk ()
  "Revert the diff hunk at point to its original HEAD text.
The change group shown as an inline diff is replaced by its original
lines without saving the buffer; undo restores the reverted text.
The minimap and any remaining inline hunks are refreshed immediately,
even when `diff-minimap-live-diff' is nil."
  (interactive)
  (unless (buffer-file-name)
    (user-error "Buffer has no file"))
  (when buffer-read-only
    (user-error "Buffer is read-only"))
  ;; Revert what is currently visible in the buffer, even when live diff
  ;; updates are disabled and the saved file no longer matches it.
  (let* ((diff-minimap-live-diff t)
         (line (line-number-at-pos))
         (region (diff-minimap--change-region-at-line line)))
    (unless region
      (user-error "No diff hunk at line %d" line))
    (diff-minimap--revert-change-region region)
    (when (bound-and-true-p diff-minimap-mode)
      (diff-minimap--refresh-display t))
    (message "Reverted hunk at line %d" line)))

(defun diff-minimap--refresh-inline-hunk ()
  "Recompute inline hunk overlays after saving the current buffer.
Each overlay records a marker at its hunk start, so it follows edits.
Overlays whose hunk no longer exists in the new diff are dropped."
  (let ((markers nil)
        (found nil)
        (suspended-line (diff-minimap--suspended-jump-line)))
    (dolist (ov (overlays-in (point-min) (point-max)))
      (when (overlay-get ov 'diff-minimap-hunk)
        (setq found t)
        (let ((marker (overlay-get ov 'diff-minimap-hunk-marker)))
          (when (markerp marker)
            ;; `diff-minimap--delete-hunk-overlay' releases the overlay's
            ;; marker, so keep an independent marker for rebuilding.
            (push (copy-marker (marker-position marker)) markers)))
        (diff-minimap--delete-hunk-overlay ov)))
    (when found
      (diff-minimap--cache-faces)
      (let* ((data (diff-minimap--collect-diff-data))
             (full-patch (and data
                              (buffer-file-name)
                              (diff-minimap--current-patch (buffer-file-name)))))
        (diff-minimap--prune-hidden-hunks data)
        (dolist (marker markers)
          (when (marker-position marker)
            (let* ((line (line-number-at-pos marker))
                   (hunk (cl-find-if
                          (lambda (h)
                            (<= (nth 1 h) line (max (nth 1 h) (nth 2 h))))
                          data)))
              (when hunk
                (ignore-errors
                  (diff-minimap--show-hunk-overlay hunk (nth 1 hunk) full-patch)))))
          (set-marker marker nil))))
    (when diff-minimap--collapsed
      (diff-minimap--update-collapse))
    (diff-minimap--preserve-jump-preview suspended-line)))

(defun diff-minimap--current-buffer-has-changes-p ()
  "Return non-nil if the current buffer has local changes.
During an Ediff session, always return non-nil so the dual-column
minimap is not hidden."
  (or diff-minimap--ediff-control-buffer
      (and (diff-minimap--backend-available-p)
           (ignore-errors (diff-minimap--collect-diff-data)))))

(defun diff-minimap--activate-buffer ()
  "Show the sidebar and inline hunks for the current enabled buffer."
  (when (and diff-minimap--sidebar-intended
             (bound-and-true-p diff-minimap-mode)
             (eq (current-buffer) (window-buffer (selected-window))))
    (cond
     ((diff-minimap--current-buffer-has-changes-p)
      (if (and (get-buffer-window diff-minimap--buffer-name 0)
               (eq diff-minimap--last-buffer (current-buffer)))
          (progn
            (diff-minimap--render)
            (when (and diff-minimap-inline-preview
                       diff-minimap--inline-active
                       (not diff-minimap--ediff-control-buffer)
                       (not diff-minimap--inline-suspended))
              (diff-minimap--show-all-inline-hunks)))
        (diff-minimap--open-sidebar)))
     ((eq diff-minimap--last-buffer (current-buffer))
      (diff-minimap--close-sidebar)))))

(defun diff-minimap--change-major-mode ()
  "Clean up before `kill-all-local-variables' disables the mode.
`revert-buffer' and major-mode changes kill buffer-local variables
without running the mode's turn-off body, which would otherwise
leave stale inline overlays and timers behind."
  (when (bound-and-true-p diff-minimap-mode)
    (when (timerp diff-minimap--live-diff-timer)
      (cancel-timer diff-minimap--live-diff-timer)
      (setq diff-minimap--live-diff-timer nil))
    (diff-minimap--remove-hunk-overlays)
    (diff-minimap--remove-collapse-overlays)
    (diff-minimap--restore-jump-preview)
    (diff-minimap--clear-hidden-hunks)
    (diff-minimap--fringe-clear)
    (setq diff-minimap--inline-active nil
          diff-minimap--collapsed nil
          diff-minimap--collapse-context nil
          diff-minimap--collapsed-ranges nil
          diff-minimap--last-visible-ranges nil
          diff-minimap--last-geometry nil
          diff-minimap--last-display-deletions nil
          diff-minimap--inline-suspended nil
          diff-minimap--sidebar-intended nil)
    (when (eq diff-minimap--last-buffer (current-buffer))
      (diff-minimap--close-sidebar))
    (diff-minimap--maybe-remove-global-integration (current-buffer))))

(defun diff-minimap--after-revert ()
  "Refresh the minimap after `revert-buffer' if the mode survived.
A manual `revert-buffer' kills buffer-local modes through
`normal-mode', so there is nothing to restore.  Auto-revert passes
`preserve-modes', leaving the mode enabled; rebuild its overlays and
sidebar from the reread text in that case."
  (when (bound-and-true-p diff-minimap-mode)
    (diff-minimap--remove-hunk-overlays)
    (diff-minimap--activate-buffer)
    (when (and diff-minimap-inline-preview
               diff-minimap--inline-active
               (not diff-minimap--ediff-control-buffer)
               (not diff-minimap--inline-suspended))
      (diff-minimap--show-all-inline-hunks))
    (diff-minimap--update-collapse)))

(defun diff-minimap--clear-sidebar-display ()
  "Erase the minimap buffer contents."
  (when-let* ((mm-buf (get-buffer diff-minimap--buffer-name)))
    (with-current-buffer mm-buf
      (let ((inhibit-read-only t))
        (erase-buffer)
        (diff-minimap--clear-overlays)))))

(defun diff-minimap--close-sidebar ()
  "Delete the minimap side window and clear its display."
  (when-let* ((win (get-buffer-window diff-minimap--buffer-name 0)))
    (delete-window win))
  (diff-minimap--fringe-clear)
  (diff-minimap--clear-sidebar-display)
  (setq diff-minimap--last-buffer nil))

(defun diff-minimap--open-sidebar ()
  "Create, configure, and render the minimap side window."
  (let* ((mm-buf (get-buffer-create diff-minimap--buffer-name))
         ;; Create at least six columns wide so Emacs has room to apply
         ;; the fringe and scroll-bar settings below; very narrow windows
         ;; otherwise keep the frame defaults and leave no text area.
         (create-width (max diff-minimap-width 6))
         (win (or (get-buffer-window mm-buf 0)
                  (display-buffer-in-side-window
                   mm-buf
                   `((side . ,diff-minimap-side)
                     (window-width . ,create-width)
                     (no-delete-other-windows . t)
                     (no-other-window . t)
                     (preserve-size . (t . nil)))))))
    (when win
      (set-window-parameter win 'no-delete-other-windows t)
      (set-window-parameter win 'no-other-window t)
      ;; The buffer-local fringe widths only take effect when the window
      ;; is created; set them explicitly so the first open does not lose
      ;; most of the sidebar's width to two empty fringes.  Drop the
      ;; scroll bar too: the minimap is a fixed, read-only overview and
      ;; every pixel of width is needed for the diff colours.
      (set-window-fringes win 0 0)
      (set-window-scroll-bars win nil nil)
      (when (/= (window-width win) diff-minimap-width)
        (window-resize win (- diff-minimap-width (window-width win)) t t)))
    (with-current-buffer mm-buf
      (setq window-size-fixed 'width)
      (setq buffer-read-only t)
      (setq cursor-type nil)
      (setq line-spacing 0)
      (setq-local truncate-lines t)
      (setq-local left-fringe-width 0)
      (setq-local right-fringe-width 0)
      (setq-local vertical-scroll-bar nil)
      (face-remap-set-base 'default :height diff-minimap-font-scale)
      (let ((map (make-sparse-keymap)))
        (define-key map [down-mouse-1] #'diff-minimap--drag-handler)
        (define-key map [mouse-1] #'diff-minimap--click-handler)
        (define-key map [mouse-3] #'diff-minimap--click-show-hunk)
        (define-key map [wheel-up] #'diff-minimap-mouse-wheel-up)
        (define-key map [wheel-down] #'diff-minimap-mouse-wheel-down)
        (define-key map [mouse-4] #'diff-minimap-mouse-wheel-up)
        (define-key map [mouse-5] #'diff-minimap-mouse-wheel-down)
        (use-local-map map))
      (setq-local mode-line-format nil)
      (setq-local header-line-format nil))
    (setq diff-minimap--last-buffer (current-buffer))
    (diff-minimap--render win)
    (when win
      (let ((buf (current-buffer)))
        (run-with-timer
         0.2 nil
         (lambda ()
           (when (and (buffer-live-p buf)
                      (window-live-p win)
                      (get-buffer-window diff-minimap--buffer-name 0)
                      (eq buf diff-minimap--last-buffer))
             (with-current-buffer buf
               (diff-minimap--render win)))))))
    (when (and diff-minimap-inline-preview
               (not diff-minimap--ediff-control-buffer))
      (let ((buf (current-buffer)))
        (run-with-timer
         0 nil
         (lambda ()
           (when (and (buffer-live-p buf)
                      (with-current-buffer buf
                        (bound-and-true-p diff-minimap-mode)))
             (with-current-buffer buf
               (diff-minimap--show-all-inline-hunks)))))))
    win))

;;;###autoload
(defun diff-minimap-toggle ()
  "Toggle the diff minimap for the current buffer.
The mode is buffer-local: enabling it affects only the file where it
was invoked, and other files with their own minimap stay untouched.
The sidebar is only shown for buffers with local changes; in a
buffer without changes, opening it is refused."
  (interactive)
  (cond
   ((bound-and-true-p diff-minimap-mode)
    (diff-minimap-mode -1))
   ((not (diff-minimap--current-buffer-has-changes-p))
    (user-error "No local changes in this file"))
   (t
    (diff-minimap-mode 1))))

(defun diff-minimap--activate-after-startup (buf)
  "Retry activation in BUF after the diff backend has initialized.
`prog-mode-hook' runs before diff-hl's find-file update, so the first
activation can see no diff data even when the file has changes."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (when (and (bound-and-true-p diff-minimap-mode)
                 (eq buf (window-buffer (selected-window))))
        (when (and (memq diff-minimap-diff-backend '(diff-hl auto))
                   (bound-and-true-p diff-hl-mode)
                   (fboundp 'diff-hl-update)
                   (null (ignore-errors (diff-minimap--collect-diff-data))))
          (ignore-errors (diff-hl-update)))
        (diff-minimap--activate-buffer)))))

;;;###autoload
(defun diff-minimap-turn-on ()
  "Enable `diff-minimap-mode' in the current file buffer.
Do nothing in buffers without a file.  Add this to `prog-mode-hook'
to start the minimap automatically in programming buffers."
  (when (buffer-file-name)
    (diff-minimap-mode 1)
    (let ((buf (current-buffer)))
      (run-with-timer
       0.2 nil #'diff-minimap--activate-after-startup buf))))

;;;###autoload
(defun diff-minimap-ediff-setup ()
  "Open the diff minimap during an Ediff session.
The mode stays buffer-local: the dual-column minimap is only shown
when at least one of the Ediff file buffers already enables it."
  (interactive)
  (let ((session-buffers
         (delq nil
               (list (and (boundp 'ediff-buffer-A)
                          (buffer-live-p ediff-buffer-A)
                          ediff-buffer-A)
                     (and (boundp 'ediff-buffer-B)
                          (buffer-live-p ediff-buffer-B)
                          ediff-buffer-B)
                     (and (boundp 'ediff-buffer-C)
                          (buffer-live-p ediff-buffer-C)
                          ediff-buffer-C)))))
    (when (cl-some (lambda (buf)
                     (buffer-local-value 'diff-minimap-mode buf))
                   session-buffers)
      (setq diff-minimap--ediff-control-buffer (current-buffer))
      ;; Inline hunks would mask Ediff's own highlights.  Hide them for the
      ;; session, but keep `diff-minimap--inline-active' so they come back
      ;; when the Ediff windows are left.
      (diff-minimap--suspend-ediff-inline-hunks)
      (unless (get-buffer-window diff-minimap--buffer-name)
        (run-with-idle-timer 0 nil
          (lambda ()
            (let* ((ed-ctrl diff-minimap--ediff-control-buffer)
                   (a-b (and ed-ctrl (buffer-live-p ed-ctrl) (with-current-buffer ed-ctrl (and (boundp 'ediff-buffer-A) ediff-buffer-A))))
                   (b-b (and ed-ctrl (buffer-live-p ed-ctrl) (with-current-buffer ed-ctrl (and (boundp 'ediff-buffer-B) ediff-buffer-B))))
                   (c-b (and ed-ctrl (buffer-live-p ed-ctrl) (with-current-buffer ed-ctrl (and (boundp 'ediff-buffer-C) ediff-buffer-C)))))
              (when (and a-b b-b (not (get-buffer-window diff-minimap--buffer-name 0)))
                (let ((win (or (get-buffer-window a-b 0)
                               (get-buffer-window b-b 0)
                               (get-buffer-window c-b 0))))
                  (when win
                    (with-selected-window win
                      (when (bound-and-true-p diff-minimap-mode)
                        (setq diff-minimap--sidebar-intended t)
                        (diff-minimap--open-sidebar)))))))))))))

(defun diff-minimap-ediff-teardown ()
  "Hide the minimap when Ediff quits.
The file buffers keep their buffer-local `diff-minimap-mode' state;
the sidebar is re-opened by the next command when an enabled file is
selected again."
  (when diff-minimap--ediff-control-buffer
    (setq diff-minimap--ediff-control-buffer nil
          diff-minimap--ediff-visible nil)
    (when (get-buffer-window diff-minimap--buffer-name 0)
      (diff-minimap--close-sidebar))))

(defun diff-minimap-ediff-debug ()
  "Print diagnostic info about the Ediff dual-column minimap state.
Run this from the Ediff control panel (the small \"*Ediff Control Panel*\"
buffer) while an Ediff session is active."
  (interactive)
  (let* ((ctrl diff-minimap--ediff-control-buffer)
         (ctrl-live (and ctrl (buffer-live-p ctrl)))
         (a-buf (and ctrl-live (with-current-buffer ctrl (bound-and-true-p ediff-buffer-A))))
         (b-buf (and ctrl-live (with-current-buffer ctrl (bound-and-true-p ediff-buffer-B))))
         (dual-col (and a-buf (buffer-live-p a-buf) b-buf (buffer-live-p b-buf)))
         (n-diffs (and ctrl-live (with-current-buffer ctrl
                        (and (boundp 'ediff-number-of-differences)
                             ediff-number-of-differences))))
         (ediff-dual (and dual-col
                         (with-current-buffer ctrl
                           (diff-minimap--collect-ediff-dual)))))
    (message "Ediff debug:\n  ctrl-buf: %s (live: %s)\n  buf-A: %s (live: %s)\n  buf-B: %s (live: %s)\n  dual-col: %s\n  n-diffs: %s\n  total-virt: %s\n  diff-A entries: %s\n  diff-B entries: %s\n  diff-A: %s\n  diff-B: %s"
             ctrl ctrl-live
             a-buf (and a-buf (buffer-live-p a-buf))
             b-buf (and b-buf (buffer-live-p b-buf))
             dual-col n-diffs
             (and ediff-dual (nth 0 ediff-dual))
             (and ediff-dual (length (nth 1 ediff-dual)))
             (and ediff-dual (length (nth 2 ediff-dual)))
             (and ediff-dual (nth 1 ediff-dual))
             (and ediff-dual (nth 2 ediff-dual)))))

(defun diff-minimap--call-reveal-opener (opener overlay)
  "Call OPENER for OVERLAY, accepting one- or two-argument openers."
  (condition-case nil
      (funcall opener overlay nil)
    (wrong-number-of-arguments
     (funcall opener overlay))))

(defun diff-minimap--reveal-invisible-overlays (pos)
  "Reveal invisible overlays covering POS using their own openers.
Modes such as outline and hideshow register reveal or isearch hooks on
their folding overlays; fall back to clearing the invisible property
when an overlay has no opener."
  (dolist (ov (overlays-at pos))
    (let ((invisible (overlay-get ov 'invisible)))
      (when (invisible-p invisible)
        (let ((opener (or (overlay-get ov 'reveal-toggle-invisible)
                          (and (symbolp invisible)
                               (get invisible 'reveal-toggle-invisible))
                          (overlay-get ov 'isearch-open-invisible-temporary)
                          (overlay-get ov 'isearch-open-invisible))))
          (when opener
            (ignore-errors
              (diff-minimap--call-reveal-opener opener ov))))
        (when (and (overlay-buffer ov)
                   (invisible-p (overlay-get ov 'invisible)))
          (overlay-put ov 'invisible nil))))))

(defun diff-minimap--reveal-hidden-at-point ()
  "Reveal folded or invisible content at point."
  (let ((pos (point)))
    (when (invisible-p pos)
      (cond
       ((derived-mode-p 'org-mode)
        (cond
         ((fboundp 'org-fold-show-context)
          (ignore-errors (org-fold-show-context)))
         ((fboundp 'org-show-context)
          (ignore-errors (org-show-context)))
         ((fboundp 'org-reveal)
          (ignore-errors (org-reveal)))))
       ((or (derived-mode-p 'outline-mode)
            (bound-and-true-p outline-minor-mode))
        (ignore-errors (outline-show-entry)))
       ((bound-and-true-p hs-minor-mode)
        (ignore-errors (hs-show-block))))
      (diff-minimap--reveal-invisible-overlays pos))))

(defun diff-minimap--reveal-hidden-line (line)
  "Reveal folded or invisible content on LINE."
  (save-excursion
    (goto-char (point-min))
    (forward-line (1- (max 1 line)))
    (diff-minimap--reveal-hidden-at-point)))

(defun diff-minimap--reveal-hunk (start end)
  "Reveal folding that hides the hunk from START to END.
Both ends are revealed so the whole changed region can be inspected."
  (dolist (line (delete-dups (list start end)))
    (diff-minimap--reveal-hidden-line line)))

(defun diff-minimap--pulse-range (start end)
  "Momentarily highlight lines from START to END (1-indexed, inclusive)."
  (ignore-errors
    (let ((ov (save-excursion
                (goto-char (point-min))
                (forward-line (1- start))
                (make-overlay (point)
                              (progn (forward-line (1+ (- end start)))
                                     (point))))))
      ;; Pulse can redisplay immediately; keep point at the destination.
      (pulse-momentary-highlight-overlay ov))))


;;; Search-match highlights in the minimap

(defun diff-minimap--search-clear ()
  "Remove all search-match overlays from the minimap buffer."
  (let ((mm-buf (get-buffer diff-minimap--buffer-name)))
    (when mm-buf
      (with-current-buffer mm-buf
        (dolist (ov (overlays-in (point-min) (point-max)))
          (when (overlay-get ov 'diff-minimap-search)
            (delete-overlay ov)))))))

(defun diff-minimap--search-update ()
  "Update search-match highlights in the minimap buffer."
  (when (and diff-minimap-search-highlights
             isearch-mode
             (not (string-empty-p isearch-string))
             (eq (current-buffer) diff-minimap--last-buffer)
             (get-buffer-window diff-minimap--buffer-name))
    (let ((mm-buf (get-buffer diff-minimap--buffer-name)))
      (when (and mm-buf diff-minimap--last-nrows)
        (diff-minimap--search-clear)
        (let* ((ranges (or diff-minimap--last-visible-ranges
                           (list (cons 1 (diff-minimap--buffer-lines)))))
               (deletions diff-minimap--last-display-deletions)
               (total (diff-minimap--display-line-total ranges deletions))
               (scale (/ (float total) diff-minimap--last-nrows))
               (regexp (if isearch-regexp isearch-string
                         (regexp-quote isearch-string))))
          (save-excursion
            (goto-char (point-min))
            (while (re-search-forward regexp nil t)
              (let* ((line (diff-minimap--line-to-display
                            (line-number-at-pos (match-beginning 0))
                            ranges deletions))
                     (row (min (1- diff-minimap--last-nrows)
                               (floor (/ (1- line) scale)))))
                (with-current-buffer mm-buf
                  (let ((ov (make-overlay (diff-minimap--row->pos row)
                                          (diff-minimap--row->pos (1+ row))
                                          mm-buf)))
                    (overlay-put ov 'face 'diff-minimap-search-face)
                    (overlay-put ov 'priority 4)
                    (overlay-put ov 'diff-minimap-search t)))))))))))

(defun diff-minimap--goto-hunk (hunk)
  "Move point to HUNK, reveal it, and pulse it.
HUNK is a list (TYPE START-LINE END-LINE).  When inline previews are
active, ensure the destination hunk is shown before focusing it."
  (let ((start (nth 1 hunk))
        (end (nth 2 hunk)))
    (goto-char (point-min))
    (forward-line (1- start))
    (when diff-minimap-reveal-hidden-content
      (diff-minimap--reveal-hunk start end))
    (when (and (bound-and-true-p diff-minimap-mode)
               diff-minimap-inline-preview
               diff-minimap--inline-active
               (not (diff-minimap--hunk-overlay-at-line start))
               (not (diff-minimap--hunk-hidden-p hunk)))
      (ignore-errors
        (diff-minimap--show-hunk-overlay hunk start)))
    (diff-minimap--focus-source-line start)
    (diff-minimap--pulse-range start end)))

(defun diff-minimap--nearest-hunk (hunks line)
  "Return the hunk in HUNKS nearest to LINE.
HUNKS is a list of (TYPE START END) entries.  Distance is measured to
the hunk's line range, so a hunk containing LINE wins; ties prefer the
hunk that starts first."
  (let (best best-distance)
    (dolist (hunk hunks)
      (let* ((start (nth 1 hunk))
             (end (max start (nth 2 hunk)))
             (distance (cond ((< line start) (- start line))
                             ((> line end) (- line end))
                             (t 0))))
        (when (or (null best)
                  (< distance best-distance)
                  (and (= distance best-distance)
                       (< start (nth 1 best))))
          (setq best hunk
                best-distance distance))))
    best))

(defun diff-minimap--maybe-jump-on-activate ()
  "Jump to the hunk selected by `diff-minimap-jump-on-activate'.
Do nothing when the option is nil, the buffer has no hunks, or an
Ediff session is active."
  (when (and diff-minimap-jump-on-activate
             (not diff-minimap--ediff-control-buffer))
    (let ((data (diff-minimap--collect-diff-data)))
      (when data
        (when diff-minimap-inline-preview
          (diff-minimap--show-all-inline-hunks data))
        (let ((hunk (if (eq diff-minimap-jump-on-activate 'first)
                        (car (sort (copy-sequence data)
                                   (lambda (a b)
                                     (< (nth 1 a) (nth 1 b)))))
                      (diff-minimap--nearest-hunk
                       data (line-number-at-pos)))))
          (when hunk
            (diff-minimap--goto-hunk hunk)))))))

;;;###autoload
(defun diff-minimap-next-hunk ()
  "Move point to the next diff hunk.
Uses the configured `diff-minimap-diff-backend' to find hunks."
  (interactive)
  (diff-minimap--ensure-mode)
  (let* ((data (diff-minimap--collect-diff-data))
         (current (line-number-at-pos))
         (next nil))
    (dolist (h data)
      (let ((start (nth 1 h)))
        (when (and (> start current)
                   (or (null next) (< start (nth 1 next))))
          (setq next h))))
    (diff-minimap--prune-hidden-hunks data)
    (if next
        (diff-minimap--goto-hunk next)
      (user-error "No next hunk"))))

;;;###autoload
(defun diff-minimap-previous-hunk ()
  "Move point to the previous diff hunk.
Uses the configured `diff-minimap-diff-backend' to find hunks."
  (interactive)
  (diff-minimap--ensure-mode)
  (let* ((data (diff-minimap--collect-diff-data))
         (current (line-number-at-pos))
         (prev nil))
    (dolist (h data)
      (let ((start (nth 1 h)))
        (when (and (< start current)
                   (or (null prev) (> start (nth 1 prev))))
          (setq prev h))))
    (diff-minimap--prune-hidden-hunks data)
    (if prev
        (diff-minimap--goto-hunk prev)
      (user-error "No previous hunk"))))


;;; VC diff navigation

(defvar diff-minimap--vc-diff-context nil
  "Cons (BUFFER . LINE) saved before `vc-diff' for hunk navigation.")

(defun diff-minimap--before-vc-diff (&rest _)
  "Save current buffer and line before `vc-diff'."
  (setq diff-minimap--vc-diff-context
        (and (bound-and-true-p diff-minimap-mode)
             (cons (current-buffer) (line-number-at-pos)))))

(defun diff-minimap--after-vc-diff (&rest _)
  "After `vc-diff', jump to the hunk line matching the saved source line."
  (when-let* ((context diff-minimap--vc-diff-context)
              (buf (car context))
              (line (cdr context))
              (diff-buf (get-buffer "*vc-diff*")))
    (setq diff-minimap--vc-diff-context nil)
    (with-current-buffer diff-buf
      (goto-char (point-min))
      (let ((hdr-pos nil) (new-start nil))
        (while (re-search-forward "^@@ -\\([0-9]+\\),?\\([0-9]*\\) \\+\\([0-9]+\\),?\\([0-9]*\\) @@" nil t)
          (let* ((ns (string-to-number (match-string 3)))
                 (nc (let ((c (match-string 4)))
                       (if (string-empty-p c) 1 (string-to-number c)))))
            (when (<= ns line (1- (+ ns nc)))
              (setq hdr-pos (match-beginning 0)
                    new-start ns))))
        (if (not hdr-pos)
            (goto-char (point-min))
          (goto-char hdr-pos)
          (forward-line 1)
          (catch 'found
            (while (< (point) (point-max))
              (cond
               ((looking-at "-")
                (forward-line 1))
               ((looking-at "[ +]")
                (when (= new-start line)
                  (throw 'found (recenter 0)))
                (cl-incf new-start)
                (forward-line 1))
               (t (forward-line 1)))
              (when (looking-at "^@@")
                (throw 'found nil))))
          (recenter 0))))))

(defun diff-minimap--file-buffer-filter (binding)
  "Return BINDING in file buffers, nil elsewhere.
Used for inline-diff commands so the minibuffer and buffers without a
file keep their normal bindings."
  (unless (or (minibufferp)
              (not (buffer-file-name)))
    binding))

(defvar diff-minimap-mode-map nil
  "Keymap for `diff-minimap-mode'.")

(setq diff-minimap-mode-map
      (let ((map (make-sparse-keymap)))
        (define-key map (kbd "C-c e")
          '(menu-item "" diff-minimap-show-hunk :filter diff-minimap--file-buffer-filter))
        (define-key map (kbd "C-c E")
          '(menu-item "" diff-minimap-show-all-hunks :filter diff-minimap--file-buffer-filter))
        (define-key map (kbd "C-c r")
          '(menu-item "" diff-minimap-revert-hunk :filter diff-minimap--file-buffer-filter))
        (define-key map (kbd "C-c d")
          '(menu-item "" diff-minimap-dispatch :filter diff-minimap--file-buffer-filter))
        (define-key map (kbd "M-n")
          '(menu-item "" diff-minimap-next-hunk :filter diff-minimap--file-buffer-filter))
        (define-key map (kbd "M-p")
          '(menu-item "" diff-minimap-previous-hunk :filter diff-minimap--file-buffer-filter))
        (define-key map (kbd "<f7>")
          '(menu-item "" diff-minimap-next-hunk :filter diff-minimap--file-buffer-filter))
        (define-key map (kbd "<S-f7>")
          '(menu-item "" diff-minimap-previous-hunk :filter diff-minimap--file-buffer-filter))
        (define-key map (kbd "M-<f5>")
          '(menu-item "" diff-minimap-next-hunk :filter diff-minimap--file-buffer-filter))
        (define-key map (kbd "M-S-<f5>")
          '(menu-item "" diff-minimap-previous-hunk :filter diff-minimap--file-buffer-filter))
        map))

;; Dispatch menu — uses the optional `transient' package, built in on
;; recent Emacs.  Every command keeps a direct binding, so nothing is
;; lost when `transient' is unavailable.

(defun diff-minimap-set-viewport-style (style)
  "Set `diff-minimap-viewport-style' to STYLE and redraw the viewport.
STYLE is one of `outline', `filled', `edge-bar', or `stipple'."
  (interactive
   (list (intern (completing-read "Viewport style: "
                                   '(outline filled edge-bar stipple)
                                   nil t
                                   (symbol-name diff-minimap-viewport-style)))))
  (diff-minimap--ensure-mode)
  (setq diff-minimap-viewport-style style)
  (when (get-buffer-window diff-minimap--buffer-name 0)
    (diff-minimap--update-viewport))
  (message "diff-minimap viewport style: %s" style))

(declare-function diff-minimap--dispatch-menu "diff-minimap" ())
(declare-function transient--set-layout "transient")
(declare-function transient-prefix "transient")
(declare-function transient-setup "transient")

(defun diff-minimap-dispatch ()
  "Open the diff-minimap dispatch menu.
The menu lives on the `transient' package, built in on recent
Emacs; without it every command keeps its direct binding."
  (interactive)
  (if (require 'transient nil t)
      (diff-minimap--dispatch-menu)
    (user-error "The dispatch menu needs the `transient' package")))

(eval-when-compile
  (when (bound-and-true-p byte-compile-current-file)
    (require 'transient nil t)))

(with-eval-after-load 'transient
  (transient-define-prefix diff-minimap--dispatch-menu ()
    "Dispatch a diff-minimap command."
    [["Toggle"
      ("t" "toggle the minimap sidebar" diff-minimap-toggle)
      ("c" "collapse/expand unchanged regions" diff-minimap-toggle-collapse)]
     ["Hunks"
      ("n" "next hunk" diff-minimap-next-hunk)
      ("p" "previous hunk" diff-minimap-previous-hunk)
      ("e" "toggle hunk at point" diff-minimap-show-hunk)
      ("E" "show all hunks" diff-minimap-show-all-hunks)
      ("r" "revert hunk at point" diff-minimap-revert-hunk)]
     ["Viewport"
      ("v" "set viewport style" diff-minimap-set-viewport-style)]]))

(defun diff-minimap--any-enabled-buffer-p (&optional excluding)
  "Return non-nil when a live buffer other than EXCLUDING enables the mode."
  (cl-some (lambda (buf)
             (and (buffer-live-p buf)
                  (not (eq buf excluding))
                  (buffer-local-value 'diff-minimap-mode buf)))
           (buffer-list)))

(defun diff-minimap--install-global-integration ()
  "Install the global hooks and advice shared by enabled buffers."
  (unless diff-minimap--global-hooks-installed
    (add-hook 'post-command-hook #'diff-minimap--post-command)
    (add-hook 'ediff-startup-hook #'diff-minimap-ediff-setup)
    (add-hook 'ediff-quit-hook #'diff-minimap-ediff-teardown)
    (advice-add 'vc-diff :before #'diff-minimap--before-vc-diff)
    (advice-add 'vc-diff :after #'diff-minimap--after-vc-diff)
    (if (fboundp 'ediff-setup)
        (diff-minimap--ensure-ediff-advice)
      (with-eval-after-load 'ediff
        (diff-minimap--ensure-ediff-advice)))
    (setq diff-minimap--global-hooks-installed t)))

(defun diff-minimap--remove-global-integration ()
  "Remove the global hooks and advice when no buffer enables the mode."
  (when diff-minimap--global-hooks-installed
    (remove-hook 'post-command-hook #'diff-minimap--post-command)
    (remove-hook 'ediff-startup-hook #'diff-minimap-ediff-setup)
    (remove-hook 'ediff-quit-hook #'diff-minimap-ediff-teardown)
    (advice-remove 'vc-diff #'diff-minimap--before-vc-diff)
    (advice-remove 'vc-diff #'diff-minimap--after-vc-diff)
    (diff-minimap--remove-ediff-advice)
    (setq diff-minimap--global-hooks-installed nil
          diff-minimap--ediff-control-buffer nil
          diff-minimap--ediff-visible nil)))

(defun diff-minimap--maybe-remove-global-integration (&optional excluding)
  "Remove shared integration when no buffer except EXCLUDING enables the mode."
  (unless (diff-minimap--any-enabled-buffer-p excluding)
    (when (get-buffer-window diff-minimap--buffer-name 0)
      (diff-minimap--close-sidebar))
    (diff-minimap--remove-global-integration)))

(defun diff-minimap--buffer-killed ()
  "Clean up timers and the sidebar when an enabled buffer is killed."
  (when (timerp diff-minimap--live-diff-timer)
    (cancel-timer diff-minimap--live-diff-timer)
    (setq diff-minimap--live-diff-timer nil))
  (when (eq diff-minimap--last-buffer (current-buffer))
    (diff-minimap--close-sidebar))
  (diff-minimap--maybe-remove-global-integration (current-buffer)))

;;;###autoload
(define-minor-mode diff-minimap-mode
  "Buffer-local minor mode keeping the diff minimap in sync.
When enabled, the minimap follows this buffer and updates on scroll,
edit, save, and hunk navigation.  The sidebar is only shown for
buffers with local changes.  The mode is buffer-local: other buffers
are unaffected and must enable it themselves.  By default only
fringe indicators mark changed lines; when
`diff-minimap-inline-preview' is non-nil, opening the minimap and hunk
navigation also show editable inline diffs.  Hunk navigation is on
F7/Shift-F7 and M-n/M-p.  `C-c r' reverts the hunk at point to its
HEAD text without saving.
\\{diff-minimap-mode-map}"
  :lighter " DMap"
  :keymap diff-minimap-mode-map
  (if diff-minimap-mode
      (progn
        (setq diff-minimap--sidebar-intended t)
        (add-hook 'after-change-functions #'diff-minimap--after-change nil t)
        (add-hook 'after-save-hook #'diff-minimap--after-save nil t)
        (add-hook 'after-save-hook #'diff-minimap--refresh-inline-hunk nil t)
        (add-hook 'isearch-update-post-hook #'diff-minimap--search-update nil t)
        (add-hook 'isearch-mode-end-hook #'diff-minimap--search-clear nil t)
        (add-hook 'kill-buffer-hook #'diff-minimap--buffer-killed nil t)
        (add-hook 'change-major-mode-hook #'diff-minimap--change-major-mode nil t)
        (add-hook 'after-revert-hook #'diff-minimap--after-revert nil t)
        (diff-minimap--install-global-integration)
        (diff-minimap--activate-buffer)
        (diff-minimap--maybe-jump-on-activate))
    (remove-hook 'after-change-functions #'diff-minimap--after-change t)
    (remove-hook 'after-save-hook #'diff-minimap--after-save t)
    (remove-hook 'after-save-hook #'diff-minimap--refresh-inline-hunk t)
    (remove-hook 'isearch-update-post-hook #'diff-minimap--search-update t)
    (remove-hook 'isearch-mode-end-hook #'diff-minimap--search-clear t)
    (remove-hook 'kill-buffer-hook #'diff-minimap--buffer-killed t)
    (remove-hook 'change-major-mode-hook #'diff-minimap--change-major-mode t)
    (remove-hook 'after-revert-hook #'diff-minimap--after-revert t)
    (when (timerp diff-minimap--live-diff-timer)
      (cancel-timer diff-minimap--live-diff-timer)
      (setq diff-minimap--live-diff-timer nil))
    (diff-minimap--remove-hunk-overlays)
    (diff-minimap--remove-collapse-overlays)
    (diff-minimap--restore-jump-preview)
    (diff-minimap--clear-hidden-hunks)
    (diff-minimap--fringe-clear)
    (setq diff-minimap--sidebar-intended nil
          diff-minimap--inline-active nil
          diff-minimap--collapsed nil
          diff-minimap--collapse-context nil
          diff-minimap--collapsed-ranges nil
          diff-minimap--last-visible-ranges nil
          diff-minimap--last-geometry nil
          diff-minimap--last-display-deletions nil
          diff-minimap--inline-suspended nil)
    (when (and (get-buffer-window diff-minimap--buffer-name 0)
               (or (eq diff-minimap--last-buffer (current-buffer))
                   (eq (current-buffer) (window-buffer (selected-window)))))
      (diff-minimap--close-sidebar))
    (diff-minimap--maybe-remove-global-integration)))

;;
;; Do not bind `C-x v m' or `C-x v M' here: they are stock VC keys
;; (`vc-merge' and the `vc-diff-mergebase'/`vc-log-mergebase' prefix).
;; Toggle the minimap from `M-x diff-minimap-toggle' or bind it yourself.
;; Hunk navigation (F7/Shift-F7, M-n/M-p) lives in `diff-minimap-mode-map'
;; so it only applies in buffers where the mode is enabled.

(defvar diff-minimap-hunk-repeat-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "]") #'diff-minimap-next-hunk)
    (define-key map (kbd "[") #'diff-minimap-previous-hunk)
    map)
  "Repeat map for `diff-minimap-next-hunk' and `diff-minimap-previous-hunk'.
When `repeat-mode' is enabled, after a hunk navigation command such as
F7 or M-n, pressing `]' or `[' repeats the hunk navigation without the
prefix.")

(dolist (cmd '(diff-minimap-next-hunk diff-minimap-previous-hunk))
  (put cmd 'repeat-map 'diff-minimap-hunk-repeat-map))


;;; Ediff integration

(defvar diff-minimap--ediff-advised nil
  "Whether `ediff-setup' has been advised to close the minimap.")

(defun diff-minimap--ediff-session-buffers ()
  "Return the live buffers that belong to the current Ediff session."
  (when (and diff-minimap--ediff-control-buffer
             (buffer-live-p diff-minimap--ediff-control-buffer))
    (with-current-buffer diff-minimap--ediff-control-buffer
      (delq nil
            (list (and (bound-and-true-p ediff-buffer-A)
                       (buffer-live-p ediff-buffer-A)
                       ediff-buffer-A)
                  (and (bound-and-true-p ediff-buffer-B)
                       (buffer-live-p ediff-buffer-B)
                       ediff-buffer-B)
                  (and (bound-and-true-p ediff-buffer-C)
                       (buffer-live-p ediff-buffer-C)
                       ediff-buffer-C))))))

(defun diff-minimap--ediff-session-visible-p ()
  "Return non-nil when the current Ediff session is visible.
Only windows in the selected frame and tab are considered, so
leaving the Ediff tab with `tab-bar-history-back' counts as
leaving the session even though its control buffer is still live."
  (and diff-minimap--ediff-control-buffer
       (buffer-live-p diff-minimap--ediff-control-buffer)
       (get-buffer-window diff-minimap--ediff-control-buffer)))

(defun diff-minimap--suspend-ediff-inline-hunks ()
  "Hide inline hunks in the current Ediff session's buffers.
The buffers keep `diff-minimap--inline-active' and record the
suspension in `diff-minimap--inline-suspended', so
`diff-minimap--restore-suspended-inline-hunks' can bring the hunks
back after the Ediff windows are left."
  (dolist (buf (diff-minimap--ediff-session-buffers))
    (with-current-buffer buf
      (when (and diff-minimap--inline-active
                 (not diff-minimap--inline-suspended)
                 (cl-some (lambda (ov) (overlay-get ov 'diff-minimap-hunk))
                          (overlays-in (point-min) (point-max))))
        (diff-minimap--remove-hunk-overlays)
        (setq diff-minimap--inline-suspended t)))))

(defun diff-minimap--restore-suspended-inline-hunks ()
  "Restore inline hunks hidden for Ediff in the current buffer.
Does nothing while the Ediff windows are visible."
  (when diff-minimap--inline-suspended
    (cond
     ((or (not diff-minimap--inline-active)
          (not (bound-and-true-p diff-minimap-mode)))
      (setq diff-minimap--inline-suspended nil))
     ((not (diff-minimap--ediff-session-visible-p))
      (setq diff-minimap--inline-suspended nil)
      ;; Inline hunks are git-only; ignore the Ediff backend here so the
      ;; hunk line numbers match the git patch even while the Ediff
      ;; control buffer is still live.
      (let ((diff-minimap-diff-backend 'vc))
        (diff-minimap--show-all-inline-hunks))))))

(defun diff-minimap--before-ediff-setup (&rest _)
  "Close the minimap before ediff creates its window layout.
Side windows cannot be split by ediff, so the minimap must be
closed first.  It will be re-opened by `ediff-startup-hook' via
`diff-minimap-ediff-setup'.  Only the sidebar is closed here;
inline hunks are suspended by the startup hook and restored when
the Ediff windows are left."
  (when (get-buffer-window diff-minimap--buffer-name 0)
    (diff-minimap--close-sidebar)))

(defun diff-minimap--ensure-ediff-advice ()
  "Install `:before' advice on `ediff-setup' if not already done."
  (when (diff-minimap--any-enabled-buffer-p)
    (unless diff-minimap--ediff-advised
      (advice-add 'ediff-setup :before #'diff-minimap--before-ediff-setup)
      (setq diff-minimap--ediff-advised t))))

(defun diff-minimap--remove-ediff-advice ()
  "Remove the `:before' advice on `ediff-setup'."
  (when diff-minimap--ediff-advised
    (advice-remove 'ediff-setup #'diff-minimap--before-ediff-setup)
    (setq diff-minimap--ediff-advised nil)))

(provide 'diff-minimap)
;;; diff-minimap.el ends here
