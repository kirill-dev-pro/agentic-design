#+build !js
package agentic_design

import "core:fmt"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import nvg "nanovg"

// Projects (decisions 94 and 95): the dashboard groups the .pen files it lists by the git
// repository they are in. A project is a repository: every clone of one remote and every
// linked worktree (`git worktree add`) is a checkout of the same project, never a project of
// its own. Nothing is stored and git is never run: a file's repository is found by walking
// up from its folder to the first `.git` (a folder, or the file a worktree or a submodule
// has), the remote is read from its config and the branch from HEAD. Files outside a
// repository belong to no project and stay in All files and Recents.

Repo_Ref :: struct {
	key:    string, // the project: the origin remote as "host/owner/name", or the repository's folder when it has no remote; "" = not in a repository
	name:   string, // the project's name: the last part of the key
	tree:   string, // the working tree the folder is in
	branch: string, // of `tree`; a short commit id when HEAD is detached
	linked: bool, // `tree` is a linked worktree or a submodule, not a clone's own working tree
}

Checkout :: struct {
	root, branch: string,
	linked:       bool,
}

Project :: struct {
	key:       string,
	name:      string,
	root:      string, // its first checkout's folder: where it is shown to be, and where new files go
	checkouts: [dynamic]Checkout, // those with .pen files: clones before worktrees, the shortest path first
	files:     [dynamic]File_Item, // in the dashboard's order
}

PROJECT_MENU := [?]string{"Open", "Reveal in Finder", "-", "Hide project"}

@(private = "file")
repo_cache: map[string]Repo_Ref // folder -> its repository; every entry owns its strings

// The repository a folder is in. Cached until the next scan of the files (repos_forget),
// so a branch switched meanwhile shows with that scan.
repo_of :: proc(dir: string) -> Repo_Ref {
	if r, ok := repo_cache[dir]; ok do return r
	r: Repo_Ref
	if !repo_outside(dir) {
		found: bool
		if r, found = repo_at(dir); !found {
			if parent := fs_dir(dir); parent != dir do r = repo_of(parent)
		}
	}
	kept := Repo_Ref{strings.clone(r.key), strings.clone(r.name), strings.clone(r.tree), strings.clone(r.branch), r.linked}
	repo_cache[strings.clone(dir)] = kept
	return kept
}

repos_forget :: proc() {
	for dir, r in repo_cache {
		delete(dir)
		delete(r.key)
		delete(r.name)
		delete(r.tree)
		delete(r.branch)
	}
	clear(&repo_cache)
}

// Where the walk up ends: the home folder and the indexed folder are never a project (a
// home folder kept in git would make one project of every file), and nothing is above "/".
@(private = "file")
repo_outside :: proc(dir: string) -> bool {
	if dir == "" || dir == "." || dir == "/" do return true
	if home, _ := fs_home(context.temp_allocator); dir == home do return true
	return dir == files_root()
}

@(private = "file")
repo_at :: proc(dir: string, depth := 0) -> (r: Repo_Ref, ok: bool) {
	git := fmt.tprintf("%s/.git", dir)
	if !fs_exists(git) do return
	// `gitdir` holds this working tree's HEAD, `common` the repository's config; `home` is
	// the folder that stands for a repository without a remote
	gitdir, common, home := git, git, dir
	linked := false
	if !fs_is_dir(git) {
		// a linked worktree or a submodule: ".git" is a file, "gitdir: <where its data is>"
		data, err := fs_read(git, context.temp_allocator)
		if err != nil do return
		line := strings.trim_space(string(data))
		if !strings.has_prefix(line, "gitdir:") do return
		gitdir = repo_path(dir, strings.trim_space(line[7:]))
		common, linked = gitdir, true
		// a worktree's data names the repository's own ("commondir", usually "../.."); a
		// submodule has none and keeps its own config
		if c, cerr := fs_read(fmt.tprintf("%s/commondir", gitdir), context.temp_allocator); cerr == nil {
			common = repo_path(gitdir, strings.trim_space(string(c)))
			home = fs_dir(common) if fs_base(common) == ".git" else common // a bare repository: its own folder
		}
	}
	head, herr := fs_read(fmt.tprintf("%s/HEAD", gitdir), context.temp_allocator)
	if herr != nil do return // a stray ".git", not a repository
	key, name := home, strings.trim_suffix(fs_base(home), ".git")
	if config, cerr := fs_read(fmt.tprintf("%s/config", common), context.temp_allocator); cerr == nil {
		if url := repo_remote(string(config)); url != "" do key, name = repo_key(url, home, depth)
	}
	return {key, name, dir, repo_branch(strings.trim_space(string(head))), linked}, true
}

// The url of the remote "origin" in a repository's config, or of its first remote.
@(private = "file")
repo_remote :: proc(config: string) -> string {
	text := config
	section, first := "", ""
	for line in strings.split_lines_iterator(&text) {
		l := strings.trim_space(line)
		if l == "" || l[0] == '#' || l[0] == ';' do continue
		if l[0] == '[' {
			section = l
			continue
		}
		if !strings.has_prefix(section, "[remote ") do continue
		eq := strings.index_byte(l, '=')
		if eq < 0 || !strings.equal_fold(strings.trim_space(l[:eq]), "url") do continue
		url := strings.trim(strings.trim_space(l[eq + 1:]), "\"")
		if strings.contains(section, "\"origin\"") do return url
		if first == "" do first = url
	}
	return first
}

// One name for a remote however it is written: "git@github.com:Owner/Name.git",
// "ssh://git@github.com/owner/name" and "https://user@github.com/owner/name.git" are all
// "github.com/owner/name". A remote that is a folder of this Mac (a clone of a local
// repository) is that repository's project. The name is the remote's last part as written.
@(private = "file")
repo_key :: proc(url, home: string, depth: int) -> (key, name: string) {
	u := url
	if strings.has_prefix(u, "file://") do u = u[7:]
	if strings.has_prefix(u, "~/") {
		h, _ := fs_home(context.temp_allocator)
		u = fmt.tprintf("%s%s", h, u[1:])
	}
	if strings.has_prefix(u, "/") || strings.has_prefix(u, ".") || (len(u) > 1 && u[1] == ':') {
		path := strings.trim_suffix(repo_path(home, u), "/.git")
		if depth < 3 {
			if r, ok := repo_at(path, depth + 1); ok do return r.key, r.name
		}
		return path, strings.trim_suffix(fs_base(path), ".git")
	}
	if i := strings.index(u, "://"); i >= 0 {
		u = u[i + 3:]
		host, rest := u, ""
		if slash := strings.index_byte(u, '/'); slash >= 0 do host, rest = u[:slash], u[slash:]
		if at := strings.last_index_byte(host, '@'); at >= 0 do host = host[at + 1:]
		if colon := strings.index_byte(host, ':'); colon >= 0 do host = host[:colon] // a port
		u = fmt.tprintf("%s%s", host, rest)
	} else if colon := strings.index_byte(u, ':'); colon >= 0 {
		host := u[:colon]
		if at := strings.last_index_byte(host, '@'); at >= 0 do host = host[at + 1:]
		u = fmt.tprintf("%s/%s", host, strings.trim_left(u[colon + 1:], "/"))
	}
	u = strings.trim_suffix(strings.trim_right(u, "/"), ".git")
	return strings.to_lower(u, context.temp_allocator), fs_base(u)
}

@(private = "file")
repo_path :: proc(base, path: string) -> string {
	joined := path if fs_path_is_abs(path) else fmt.tprintf("%s/%s", base, path)
	cleaned, _ := filepath.clean(joined, context.temp_allocator)
	return cleaned
}

@(private = "file")
repo_branch :: proc(head: string) -> string {
	if strings.has_prefix(head, "ref:") do return strings.trim_prefix(strings.trim_space(head[4:]), "refs/heads/")
	return head[:min(len(head), 7)]
}

// The projects of the listed files, in the order of each one's first file (so the
// dashboard's sort orders them: the project edited last comes first), or by name.
// Temporary allocator.
projects_list :: proc(items: []File_Item) -> []Project {
	out := make([dynamic]Project, 0, 16, context.temp_allocator)
	at := make(map[string]int, 16, context.temp_allocator)
	for it in items {
		r := repo_of(fs_dir(it.path))
		if r.key == "" do continue
		i, has := at[r.key]
		if !has {
			i = len(out)
			at[r.key] = i
			append(&out, Project{key = r.key, name = r.name, checkouts = make([dynamic]Checkout, context.temp_allocator), files = make([dynamic]File_Item, context.temp_allocator)})
		}
		p := &out[i]
		append(&p.files, it)
		known := false
		for c in p.checkouts do if c.root == r.tree do known = true
		if !known do append(&p.checkouts, Checkout{r.tree, r.branch, r.linked})
	}
	for &p in out {
		// the first checkout stands for the project: a clone before a worktree, then the one
		// nearest the top of the disk (the user's own rather than a copy deep in an agent's
		// workspace), so it does not change as files are edited
		slice.sort_by(p.checkouts[:], proc(a, b: Checkout) -> bool {
			if a.linked != b.linked do return !a.linked
			da, db := strings.count(a.root, "/"), strings.count(b.root, "/")
			if da != db do return da < db
			return a.root < b.root
		})
		p.root = p.checkouts[0].root
	}
	if settings.dash_sort == .Name {
		slice.sort_by(out[:], proc(a, b: Project) -> bool {
			na, nb := strings.to_lower(a.name, context.temp_allocator), strings.to_lower(b.name, context.temp_allocator)
			if na != nb do return na < nb
			return a.key < b.key
		})
	}
	return out[:]
}

// Where a file is inside its project, for its card: the folder under the working tree, and
// the checkout when the project shows more than one: its branch, with its folder when
// another checkout is on the same branch (the project's first checkout needs none: its
// folder is the one the project's line shows).
project_place :: proc(p: ^Project, path: string) -> string {
	r := repo_of(fs_dir(path))
	rel := strings.trim_prefix(strings.trim_prefix(fs_dir(path), r.tree), "/")
	if len(p.checkouts) < 2 do return rel
	same := 0
	for c in p.checkouts do if c.branch == r.branch do same += 1
	on := fmt.tprintf("on %s", r.branch)
	if same > 1 && r.tree != p.root do on = fmt.tprintf("on %s in %s", r.branch, short_dir(r.tree))
	if rel == "" do return on
	return fmt.tprintf("%s · %s", rel, on)
}

// Where a new design of the project goes: the folder of its first checkout that holds the
// most .pen files (the first of them in the dashboard's order when several hold as many).
project_new_dir :: proc(p: ^Project) -> string {
	tree := p.root
	counts := make(map[string]int, 8, context.temp_allocator)
	best, most := tree, 0
	for f in p.files {
		dir := fs_dir(f.path)
		if repo_of(dir).tree != tree do continue
		counts[dir] += 1
	}
	for f in p.files {
		dir := fs_dir(f.path)
		if n := counts[dir]; n > most do best, most = dir, n
	}
	return best
}

// The folder for a new design while the dashboard shows a project; "" otherwise.
dash_project_dir :: proc() -> string {
	if app.tab >= 0 || dash.view != .Projects || dash.project == "" do return ""
	for &p in projects_list(files_list(false)) do if p.key == dash.project do return project_new_dir(&p)
	return ""
}

// Opens a project by its key ("" shows the list).
dash_show_project :: proc(key: string) {
	if dash.project == key do return
	delete(dash.project)
	dash.project = strings.clone(key)
	dash.scroll = 0
	delete(dash.selected)
	dash.selected = ""
}

project_hide :: proc(p: ^Project) {
	name := strings.clone(p.name, context.temp_allocator)
	roots := make([dynamic]string, 0, len(p.checkouts), context.temp_allocator)
	for c in p.checkouts do append(&roots, strings.clone(c.root, context.temp_allocator))
	for r in roots do files_hide(r)
	set_status("“%s” is off the list; its files stay where they are", name)
}

// The Projects view's list, in `area` (draw_dashboard draws the header and, for an open
// project, its files).
draw_dashboard_projects :: proc(vg: ^nvg.Context, area: Rect, x0: f32, projects: []Project, search: string) {
	list := make([dynamic]^Project, 0, len(projects), context.temp_allocator)
	needle := strings.to_lower(strings.trim_space(search), context.temp_allocator)
	for &p in projects do if needle == "" || strings.contains(strings.to_lower(p.name, context.temp_allocator), needle) do append(&list, &p)

	gap: f32 = 24
	ch: f32 = 236
	cols := max(int((app.screen.x - 2 * x0 + gap) / (280 + gap)), 1)
	cw := (app.screen.x - 2 * x0 - gap * f32(cols - 1)) / f32(cols)
	content := f32((len(list) + cols - 1) / cols) * (ch + gap) + 24 + agent_input_reserve()
	dash.project_scroll = clamp(dash.project_scroll - wheel_over(area), 0, max(content - area.h, 0))
	nvg.Save(vg)
	nvg.Scissor(vg, area.x, area.y, area.w, area.h)
	saved := ui.clip
	ui.clip = area
	for p, i in list {
		col, row := i % cols, i / cols
		card := Rect{x0 + f32(col) * (cw + gap), area.y + 8 - dash.project_scroll + f32(row) * (ch + gap), cw, ch}
		if card.y > area.y + area.h || card.y + card.h < area.y do continue
		project_card(vg, card, p)
		if clicked(card) do dash_show_project(p.key)
		if hovered(card) && mouse_pressed(MOUSE_BUTTON_RIGHT) {
			delete(dash.menu_project)
			dash.menu_project = strings.clone(p.key)
			menu_open("dash.project", {app.mouse.x, app.mouse.y, 0, 0}, PROJECT_MENU[:])
		}
	}
	ui.clip = saved
	nvg.Restore(vg)
	dash.project_scroll = scrollbar(vg, "dash.projects", area, content, dash.project_scroll)
	switch {
	case len(list) > 0:
	case needle != "": label(vg, x0, area.y + 28, "No project names match.", TEXT_DIM, 13)
	case files.running: label(vg, x0, area.y + 28, "Looking for .pen files…", TEXT_DIM, 13)
	case: label(vg, x0, area.y + 28, "No projects yet. A project is a git repository with .pen files in it: save a design into a repository and it shows here.", TEXT_DIM, 13)
	}
	if pick, ok := menu_take("dash.project"); ok && dash.menu_project != "" {
		for &p in projects do if p.key == dash.menu_project {
			switch PROJECT_MENU[pick] {
			case "Open": dash_show_project(p.key)
			case "Reveal in Finder": reveal_in_finder(p.root)
			case "Hide project": project_hide(&p)
			}
			break
		}
	}
}

@(private = "file")
project_card :: proc(vg: ^nvg.Context, card: Rect, p: ^Project) {
	fill_rect(vg, card, {0.145, 0.145, 0.145, 1}, 10)
	stroke_rect(vg, card, {1, 1, 1, 0.12 if hovered(card) else 0.06}, 10)
	nvg.Save(vg)
	nvg.IntersectScissor(vg, card.x + 14, card.y, card.w - 28, 56)
	draw_lucide(vg, "folder-git-2", card.x + 21, card.y + 20, 14, TEXT_DIM, 1.6)
	label(vg, card.x + 36, card.y + 20, p.name, TEXT_FG, 13)
	n := len(p.files)
	label(vg, card.x + 14, card.y + 40, fmt.tprintf("%d file%s · %s · %s", n, "" if n == 1 else "s", project_when(p), short_dir(p.root)), TEXT_DIM, 11)
	nvg.Restore(vg)
	// previews of its first files, in the dashboard's order: one, two side by side, one
	// beside two, or four in a grid
	box := Rect{card.x + 10, card.y + 56, card.w - 20, card.h - 66}
	g: f32 = 6
	tw, th := (box.w - g) / 2, (box.h - g) / 2
	right := box.x + tw + g
	switch n {
	case 1: dash_thumb(vg, box, p.files[0], true)
	case 2:
		dash_thumb(vg, {box.x, box.y, tw, box.h}, p.files[0], false)
		dash_thumb(vg, {right, box.y, tw, box.h}, p.files[1], false)
	case 3:
		dash_thumb(vg, {box.x, box.y, tw, box.h}, p.files[0], false)
		dash_thumb(vg, {right, box.y, tw, th}, p.files[1], false)
		dash_thumb(vg, {right, box.y + th + g, tw, th}, p.files[2], false)
	case:
		for k in 0 ..< 4 do dash_thumb(vg, {box.x + f32(k % 2) * (tw + g), box.y + f32(k / 2) * (th + g), tw, th}, p.files[k], false)
	}
}

// "Edited 2 h ago", by the newest of the project's files (or as the sort says).
@(private = "file")
project_when :: proc(p: ^Project) -> string {
	modified, created, opened: i64
	for f in p.files do modified, created, opened = max(modified, f.modified), max(created, f.created), max(opened, f.opened)
	switch {
	case settings.dash_sort == .Opened && opened > 0: return fmt.tprintf("Opened %s", ago(opened))
	case settings.dash_sort == .Created: return fmt.tprintf("Created %s", ago(created))
	}
	return fmt.tprintf("Edited %s", ago(modified))
}
