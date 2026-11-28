module main;

import std::io;
import std::io::path;
import std::io::file;
import std::os;
import std::os::env;
import std::collections::list;
import nix_parser;
import ts;

extern fn CInt execvp(ZString file, ZString* argv);
extern fn CInt system(ZString command);
extern fn void* malloc(usz size);
extern fn CInt utimes(ZString path, void* times);
extern fn CInt unlink(ZString path);

struct DevShellConfig {
    String flake_content;
    List{String} paths;
}

fn void read_file_string(Path path, String* out, bool* found) {
    *found = false;

    if (!path::exists(path)) {
        return;
    }

    File f = file::open(path.str_view(), "r")!!;
    defer (void)f.close()!!;

    usz file_size = 0;
    if (try size = file::get_size(path.str_view())) {
        file_size = size;
    }

    if (file_size == 0) {
        *out = "";
        *found = true;
        return;
    }

    void* buffer_ptr = malloc(file_size + 1);
    char[] buffer = (char[])buffer_ptr[:file_size + 1];
    usz bytes_read = f.read(buffer[:file_size])!!;
    buffer[bytes_read] = '\0';

    *out = (String)buffer[:bytes_read];
    *found = true;
}

fn void touch_file(Path path) {
    // utimes with null sets atime/mtime to the current time
    (void)utimes((ZString)path.str_view(), null);
}

fn bool is_project_folder(Path path) {
  Path flake_path = path.tappend("/flake.nix")!!;
  if (path::exists(flake_path)) return true;

  Path git_path = path.tappend("/.git")!!;
  if (path::exists(git_path)) return true;

  Path project_json_path = path.tappend("/project.json")!!;
  if (path::exists(project_json_path)) return true;

  Path package_json_path = path.tappend("/package.json")!!;
  if (path::exists(package_json_path)) return true;

  Path pupspec_yaml_path = path.tappend("/pupspec.yaml")!!;
  if (path::exists(pupspec_yaml_path)) return true;

  return false;
}

fn String get_path_project_string(Path path) {
  List{String} projects;
  while (true) {
    Path? parent = path.parent();
    if (catch parent) break;

    if (is_project_folder(path)) {
      projects.push_front(path.basename());
    }

    path = parent;
  }

  String result = "";
  foreach (project : projects) {
    if (result != "") result = result.tconcat("/");
    result = result.tconcat(project);
  }

  return result;
}

fn void find_flake_nix(Path* out_path, bool* found) {
    Path search_dir = path::tcwd()!!;
    String prev_path = "";
    *found = false;

    while (search_dir.path_string.len > 0 && search_dir.path_string != prev_path) {
        Path flake_path = search_dir.tappend("/flake.nix")!!;
        if (path::exists(flake_path)) {
            *out_path = search_dir;
            *found = true;
            return;
        }
        
        if (try Path parent = search_dir.parent()) {
            prev_path = search_dir.path_string;
            search_dir = parent;
        } else {
            return;
        }
    }
}

fn void extract_devshell_config(Path project_root, DevShellConfig* out_config, bool* found) {
    *found = false;
    out_config.paths.init(tmem);
    Path flake_path = project_root.tappend("/flake.nix")!!;

    if (!path::exists(flake_path)) {
        return;
    }

    String content = "";
    bool content_found = false;
    read_file_string(flake_path, &content, &content_found);
    if (!content_found || content.len == 0) {
        return;
    }

    TsTree* tree = nix_parser::parse_ts_nix_tree(content);
    if (tree == null) {
        io::printn("Error: Failed to parse flake.nix with tree-sitter");
        return;
    }
    defer ts::tree_delete(tree);

    TsNode root = ts::tree_root_node(tree);
    Expression*? ast_opt = nix_parser::tr_source(root, &content);
    if (catch ast_opt) {
        io::printn("Error: Failed to translate tree-sitter AST");
        return;
    }
    Expression* ast = ast_opt;

    // Rewrite the AST in-place: keep only inputs referenced by outputs,
    // prune outputs to just packages.dev-shell, and drop unused let-bindings.
    nix_parser::remove_unused_flake_inputs(ast);
    Expression* let_expr = nix_parser::find_let_in_outputs(ast);
    if (let_expr != null) {
        nix_parser::remove_unused_let_definitions(let_expr);
    }

    out_config.flake_content = nix_parser::serialize_code(ast);
    nix_parser::collect_paths(ast, &out_config.paths);

    *found = true;
}

fn void generate_devshell_flake(Path project_root, DevShellConfig config) {
    Path dev_shell_dir = project_root.tappend("/.dev-shell")!!;
    path::mkdir(dev_shell_dir, true)!!;

    Path flake_path = dev_shell_dir.tappend("/flake.nix")!!;

    io::printn("Generating .dev-shell/flake.nix...");

    File f = file::open(flake_path.str_view(), "w")!!;
    (void)f.write(config.flake_content)!!;
    (void)f.write("\n")!!;
    (void)f.flush()!!;
    (void)f.close()!!;

    Path gitignore_path = dev_shell_dir.tappend("/.gitignore")!!;
    File gf = file::open(gitignore_path.str_view(), "w")!!;
    (void)gf.write("*\n")!!;
    (void)gf.flush()!!;
    (void)gf.close()!!;
}

fn String wrapper_version(Path wrapper_path) {
    String content = "";
    bool found = false;
    read_file_string(wrapper_path, &content, &found);
    if (!found) {
        return "";
    }

    String marker = "# dev-shell-version: ";
    usz start;
    if (try idx = content.index_of(marker)) {
        start = idx + marker.len;
    } else {
        return "";
    }

    DString version = dstring::temp();
    usz end = start;
    while (end < content.len && content[end] != '\n' && content[end] != '\r') {
        version.append(content[end]);
        end++;
    }

    return version.str_view();
}

fn void refresh_devshell_input(Path ds_dir) {
    Path lock_path = ds_dir.tappend("/flake.lock")!!;
    if (!path::exists(lock_path)) {
        return;
    }

    (void)path::chdir(ds_dir)!!;
    CInt status = system("nix flake update dev-shell --flake path:.");

    if (status != 0) {
        io::eprintn("Error: Failed to update the dev-shell input.");
        io::eprintn("Fix the dev-shell input manually or rerun with --ignore-version-check.");
        os::exit(1);
    }
}

fn void print_help() {
    io::printn("Usage: dev-shell [OPTIONS] [--command|-c COMMAND [ARGS...]]");
    io::printn("");
    io::printn("Options:");
    io::printn("  -c, --command COMMAND [ARGS...]  Run COMMAND inside the dev-shell environment");
    io::printn("      --ignore-version-check       Use the cached dev-shell without the version check");
    io::printn("  -h, --help                       Show this help");
}

fn void build_devshell(Path ds_dir) {
    // Remove a stale result link so a failed build can never exec an old shell
    Path result_link = ds_dir.tappend("/result")!!;
    if (path::exists(result_link)) {
        (void)unlink((ZString)result_link.str_view());
    }

    (void)path::chdir(ds_dir)!!;
    CInt status = system("nix build path:.#dev-shell");

    if (status != 0) {
        io::printn("Error: Failed to build .dev-shell (nix build path:.#dev-shell)");
        os::exit(1);
    }
}

fn String? relative_path_inside_project(String raw) {
    if (!raw.len) return path::INVALID_PATH~;
    if (raw[0] == '<' || raw[0] == '/') return path::INVALID_PATH~;
    // Dynamic path expressions cannot be copied reliably.
    if (raw.contains_char('$')) return path::INVALID_PATH~;

    String rel = raw;
    while (rel.starts_with("./")) {
        rel = rel[2..];
    }
    if (!rel.len || rel == ".") return path::INVALID_PATH~;
    if (rel == ".." || rel.starts_with("../") || rel.contains("/../") || rel.ends_with("/..")) {
        return path::INVALID_PATH~;
    }
    return rel;
}

fn bool copy_file_if_changed(Path src, Path dst) {
    String src_content = "";
    bool src_found = false;
    read_file_string(src, &src_content, &src_found);
    if (!src_found) return false;

    String dst_content = "";
    bool dst_found = false;
    read_file_string(dst, &dst_content, &dst_found);
    if (dst_found && dst_content == src_content) return false;

    Path? parent = dst.parent();
    if (try p = parent) {
        path::mkdir(p, true)!!;
    }

    File out = file::open(dst.str_view(), "wb")!!;
    (void)out.write(src_content)!!;
    (void)out.flush()!!;
    (void)out.close()!!;
    return true;
}

fn bool copy_path_if_changed(Path src, Path dst) {
    if (file::is_dir(src.str_view())) {
        (void)path::mkdir(dst, true)!!;
        PathList? entries = path::ls(tmem, src);
        if (catch entries) return false;
        bool changed = false;
        foreach (Path entry : entries) {
            Path child_src = src.tappend(entry.str_view())!!;
            Path child_dst = dst.tappend(entry.str_view())!!;
            if (copy_path_if_changed(child_src, child_dst)) changed = true;
        }
        return changed;
    }
    if (!file::exists(src.str_view())) return false;
    return copy_file_if_changed(src, dst);
}

// Mirror local path literals from the root flake into .dev-shell/ so the
// extracted flake stays self-contained (e.g. `callPackage ./nix/helper.nix`).
fn bool copy_local_paths(Path project_root, Path ds_dir, List{String}* paths) {
    bool changed = false;
    foreach (String raw : *paths) {
        if (try rel = relative_path_inside_project(raw)) {
            Path src = project_root.tappend(rel)!!;
            if (!file::exists(src.str_view())) {
                io::eprintfn("Warning: local path '%s' does not exist; not copying it", raw);
                continue;
            }
            Path dst = ds_dir.tappend(rel)!!;
            if (copy_path_if_changed(src, dst)) changed = true;
        } else {
            io::eprintfn("Warning: not copying local path '%s' (must be relative and inside the project)", raw);
        }
    }
    return changed;
}

fn void main(String[] args) {
    bool ignore_version_check = false;
    String[] command = {};

    for (usz i = 1; i < args.len; i++) {
        String arg = args[i];
        if (arg == "--help" || arg == "-h") {
            print_help();
            os::exit(0);
        }
        if (arg == "--ignore-version-check") {
            ignore_version_check = true;
            continue;
        }
        if (arg == "--command" || arg == "-c") {
            if (i + 1 >= args.len) {
                io::eprintn("Error: --command requires at least one argument");
                os::exit(1);
            }
            command = args[i + 1..];
            break;
        }
        io::eprintfn("Error: unknown argument: %s", arg);
        io::eprintn("Try 'dev-shell --help'.");
        os::exit(1);
    }

    String required_version = "";
    if (try version = env::tget_var("DEVSHELL_VERSION")) {
        required_version = version;
    }
    bool version_check_enabled = !ignore_version_check && required_version.len > 0;
    if (!ignore_version_check && !version_check_enabled) {
        io::eprintn("Warning: DEVSHELL_VERSION is not set; skipping dev-shell version check.");
    }

    Path original_cwd = path::tcwd()!!;
    Path project_root;
    bool found_flake = false;
    find_flake_nix(&project_root, &found_flake);

    if (found_flake) {
        DevShellConfig config = { .flake_content = "", .paths = {} };
        bool config_found = false;
        extract_devshell_config(project_root, &config, &config_found);

        if (config_found) {
            Path ds_dir = project_root.tappend("/.dev-shell")!!;
            (void)path::mkdir(ds_dir, true)!!;
            bool paths_changed = copy_local_paths(project_root, ds_dir, &config.paths);

            Path generated_flake = ds_dir.tappend("/flake.nix")!!;
            bool needs_regeneration = true;

            String existing_content = "";
            bool existing_found = false;
            read_file_string(generated_flake, &existing_content, &existing_found);

            if (existing_found) {
                // Compare against the exact bytes generate_devshell_flake would write
                String expected = config.flake_content.tconcat("\n");
                if (existing_content == expected) {
                    needs_regeneration = false;
                    touch_file(generated_flake);
                }
            }

            if (needs_regeneration) {
                generate_devshell_flake(project_root, config);
                // Delete stale lock so nix regenerates it against the new inputs
                Path lock_path = ds_dir.tappend("/flake.lock")!!;
                if (path::exists(lock_path)) {
                    (void)file::delete(lock_path.str_view());
                }
                build_devshell(ds_dir);
            } else {
                Path result_path = ds_dir.tappend("/result/bin/dev-shell")!!;
                bool result_exists = path::exists(result_path);
                bool stale = false;
                if (version_check_enabled && result_exists) {
                    stale = wrapper_version(result_path) != required_version;
                }
                if (!result_exists || stale || paths_changed) {
                    if (version_check_enabled && (!result_exists || stale)) {
                        if (stale) {
                            io::printn("Cached dev-shell revision does not match; updating dev-shell input and rebuilding...");
                        }
                        refresh_devshell_input(ds_dir);
                    }
                    build_devshell(ds_dir);
                }
            }

            if (version_check_enabled) {
                Path result_path = ds_dir.tappend("/result/bin/dev-shell")!!;
                String actual_version = wrapper_version(result_path);
                if (actual_version != required_version) {
                    if (actual_version.len == 0) {
                        io::eprintfn("Error: cached dev-shell has no version stamp (required '%s').", required_version);
                    } else {
                        io::eprintfn("Error: cached dev-shell revision '%s' does not match required '%s'.", actual_version, required_version);
                    }
                    io::eprintn("Update the dev-shell input or launcher, or rerun with --ignore-version-check.");
                    os::exit(1);
                }
            }

            Path exec_path = ds_dir.tappend("/result/bin/dev-shell")!!;

            ZString exec_path_z = (ZString)exec_path.str_view();

            String project_path = get_path_project_string(project_root);

            List{ZString} argv;
            argv.tinit(command.len + 4);
            argv.push(exec_path_z);
            argv.push(project_path.zstr_copy(tmem));
            argv.push(project_root.str_view().zstr_copy(tmem));
            foreach (arg : command) {
                argv.push(arg.zstr_copy(tmem));
            }
            argv.push(null);

            (void)path::chdir(original_cwd)!!;
            execvp(exec_path_z, argv.entries);

            io::printn("Error: Failed to execute dev-shell");
            os::exit(1);
        } else {
            io::printn("Error: Could not extract pkgs/deps from flake.nix");
            os::exit(1);
        }
    } else {
        io::printn("Error: Could not find flake.nix in parent directories");
        os::exit(1);
    }
}
