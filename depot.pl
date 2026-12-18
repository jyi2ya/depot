#!/usr/bin/env perl
use strict;
use warnings;
use 5.010;
use utf8;

our $VERSION = '0.2.0';

use Getopt::Long qw(GetOptionsFromArray :config bundling no_ignore_case pass_through);
use File::Basename qw(basename dirname);
use File::Spec;
use File::Temp qw(tempdir);
use File::Path qw(make_path remove_tree);
use File::Copy qw(copy);
use File::Find qw(find);
use Cwd qw(getcwd abs_path);
use Time::HiRes qw(time);
use Term::ANSIColor qw(colored);
use TOML::Tiny qw(from_toml to_toml);
use Dpkg::Deps;
use Dpkg::Control;
use Dpkg::IPC;
use Dpkg::Path qw(find_command);
use Dpkg::Version;

binmode STDOUT, ':encoding(UTF-8)';
binmode STDERR, ':encoding(UTF-8)';

my $MANIFEST_NAME = 'Depot.toml';
my %GLOBAL = (color => 'auto');
my $QUIET = 0;
my $VERBOSE = 0;
my $COLOR = 'auto';

my %HELP;
$HELP{new} = <<'EOF';
Usage: depot new <name>

Create a new directory <name> with a Depot.toml manifest.
EOF
$HELP{init} = <<'EOF';
Usage: depot init [--name <name>]

Create Depot.toml in the current directory. The package name defaults to
the name of the current directory.
EOF
$HELP{add} = <<'EOF';
Usage: depot add [OPTIONS] <DEP>...

Add runtime dependencies. Use --build to add build dependencies.

Options:
      --build       Add to build-dependencies
      --dry-run     Show what would be added without writing Depot.toml

Examples:
  depot add libfoo
  depot add 'libbar (>= 1.2)'
  depot add --build libfoo-dev cmake
EOF
$HELP{remove} = <<'EOF';
Usage: depot remove [OPTIONS] <DEP>...

Remove runtime dependencies. Use --build to remove build dependencies.

A plain package name removes an entry with that package name. An expression
with a version constraint or an alternative group must be matched exactly.

Options:
      --build       Remove from build-dependencies
      --dry-run     Show what would be removed without writing Depot.toml
EOF
$HELP{list} = <<'EOF';
Usage: depot list [OPTIONS]

List dependencies, one per line.

Options:
      --build       List build-dependencies
      --all         List both dependencies and build-dependencies
EOF
$HELP{tree} = <<'EOF';
Usage: depot tree [OPTIONS]

Show dependencies as a Cargo-style tree.

Options:
      --build       Show build-dependencies
      --all         Show both dependency sets
EOF
$HELP{build} = <<'EOF';
Usage: depot build [OPTIONS]

Build the runtime metapackage into dist/. Use --build-deps to build the
build-dependency metapackage instead.

Options:
      --build-deps  Build the build-dependency metapackage
      --build       Alias for --build-deps
      --all         Build both metapackages
EOF
$HELP{install} = <<'EOF';
Usage: depot install [OPTIONS]

Build the selected metapackage if needed, then install it with apt-get.

Options:
      --build-deps             Install the build-dependency metapackage
      --build                  Alias for --build-deps
      --all                    Install both metapackages
      --dry-run                Simulate the installation with apt-get -s
      --no-install-recommends  Pass --no-install-recommends to apt-get
      --no-sudo                Do not use sudo
EOF
$HELP{check} = <<'EOF';
Usage: depot check [OPTIONS]

Build the selected metapackage in a temporary directory and validate it
with apt-get -s install.

Options:
      --build-deps  Check the build-dependency metapackage
      --build       Alias for --build-deps
      --all         Check both metapackages
EOF
$HELP{clean} = <<'EOF';
Usage: depot clean

Remove the dist/ directory.
EOF
$HELP{show} = <<'EOF';
Usage: depot show [OPTIONS]

Print the control file that would be passed to equivs-build or mk-build-deps.

Options:
      --build-deps  Show the build-dependency control file
      --build       Alias for --build-deps
EOF
$HELP{help} = <<'EOF';
Usage: depot help [command]

Show help for a command.
EOF
$HELP{version} = <<'EOF';
Usage: depot version

Show the depot version.
EOF

# ---------------------------------------------------------------------------
# CLI and output helpers

sub color_enabled {
    return 1 if $COLOR eq 'always';
    return 0 if $COLOR eq 'never';
    return 0 if exists $ENV{NO_COLOR};
    return -t STDERR ? 1 : 0;
}

sub c {
    my ($text, $attr) = @_;
    return $text unless color_enabled();
    return colored($text, $attr);
}

sub status {
    my ($word, $msg) = @_;
    return if $QUIET;
    my $label = sprintf('%12s', $word);
    print STDERR c($label, 'green') . " $msg\n";
}

sub warning {
    my ($msg) = @_;
    print STDERR c('warning:', 'yellow') . " $msg\n";
}

sub error {
    my ($msg) = @_;
    $msg = defined $msg ? $msg : 'unknown error';
    $msg =~ s/\s+\z//;
    print STDERR c('error:', 'red') . " $msg\n";
    exit 1;
}

sub global_help {
    my $v = $VERSION;
    return <<"EOF";
depot $v
A project-local system dependency manager for Debian and Ubuntu.

Usage: depot [OPTIONS] <COMMAND> [ARGS]

Commands:
  new <name>        Create a new Depot project
  init              Initialize a Depot project in the current directory
  add <dep>...      Add runtime dependencies
  remove <dep>...   Remove runtime dependencies
  list              List dependencies
  tree              Show dependencies as a tree
  build             Build the metapackage
  install           Install the metapackage
  check             Check the generated package
  clean             Remove the dist directory
  show              Print the generated control file
  help [command]    Show help for a command
  version           Show the version

Options:
  -p, --manifest-path <PATH>  Path to Depot.toml
  -v, --verbose               Use verbose output
  -q, --quiet                 Do not print status messages
      --color <WHEN>          auto, always, never
  -h, --help                  Print help
  -V, --version               Print version
EOF
}

sub command_help {
    my ($cmd) = @_;
    return $HELP{$cmd} if defined $cmd && exists $HELP{$cmd};
    error("no such command: '$cmd'");
}

sub usage_error {
    my ($cmd, $msg) = @_;
    print STDERR c('error:', 'red') . " $msg\n\n" if defined $msg;
    if (defined $cmd) {
        print STDERR command_help($cmd);
    } else {
        print STDERR global_help();
    }
    exit 1;
}

sub check_unknown_options {
    my ($argv, $cmd) = @_;
    for my $arg (@$argv) {
        usage_error($cmd, "unknown option: '$arg'") if $arg =~ /\A-/;
    }
}

sub trim {
    my ($s) = @_;
    $s =~ s/\A\s+//;
    $s =~ s/\s+\z//;
    return $s;
}

sub format_duration {
    my ($s) = @_;
    return sprintf('%.2fs', $s) if $s < 60;
    return sprintf('%dm %.2fs', int($s / 60), $s - 60 * int($s / 60));
}

sub slurp {
    my ($path) = @_;
    open my $fh, '<', $path or return '';
    local $/;
    my $content = <$fh>;
    close $fh;
    return defined $content ? $content : '';
}

sub write_file {
    my ($path, $content) = @_;
    open my $fh, '>', $path or error("failed to write '$path': $!");
    print {$fh} $content or error("failed to write '$path': $!");
    close $fh or error("failed to close '$path': $!");
}

# ---------------------------------------------------------------------------
# Manifest

sub validate_package_name {
    my ($name) = @_;
    error('package name must be a string') if ref $name;
    error('missing package name') unless defined $name && length $name;
    error("invalid package name '$name': Debian package names must start with an alphanumeric character and contain only lowercase letters, digits, plus, minus, and period")
        unless $name =~ /\A[a-z0-9][a-z0-9+.-]+\z/;
}

sub validate_version {
    my ($version) = @_;
    error('package version must be a string') if ref $version;
    error('missing package version') unless defined $version && length $version;
    my $v = eval { Dpkg::Version->new($version) };
    error("invalid package version '$version'") if $@ || !defined $v || !$v->is_valid;
}

sub find_manifest {
    my ($explicit) = @_;
    if (defined $explicit) {
        my $path = abs_path($explicit);
        error("manifest path '$explicit' does not exist") unless defined $path;
        error("manifest path '$explicit' is not a file") unless -f $path;
        return $path;
    }
    my $dir = getcwd();
    while (1) {
        my $path = File::Spec->catfile($dir, $MANIFEST_NAME);
        return $path if -f $path;
        my $parent = dirname($dir);
        last if $parent eq $dir;
        $dir = $parent;
    }
    error("could not find '$MANIFEST_NAME' in '" . getcwd() . "' or any parent directory");
}

sub load_manifest {
    my ($path) = @_;
    open my $fh, '<:encoding(UTF-8)', $path
        or error("failed to read '$path': $!");
    local $/;
    my $content = <$fh>;
    close $fh;
    error("failed to read '$path'") unless defined $content;

    my ($data, $err) = from_toml($content);
    error("failed to parse '$path': $err") if $err;
    error("'$path' must contain a [package] table")
        unless ref $data eq 'HASH' && ref $data->{package} eq 'HASH';

    for my $key (sort keys %$data) {
        next if $key eq 'package' || $key eq 'dependencies' || $key eq 'build-dependencies';
        error("unknown key '$key' in '$path'");
    }
    for my $key (sort keys %{ $data->{package} }) {
        next if $key eq 'name' || $key eq 'version';
        error("unknown key 'package.$key' in '$path'");
    }

    my $name = $data->{package}{name};
    validate_package_name($name);
    my $version = $data->{package}{version};
    $version = '1.0' unless defined $version;
    validate_version($version);
    $version = "$version";

    my @dependencies;
    my @build_dependencies;
    for my $spec (['dependencies', 0], ['build-dependencies', 1]) {
        my ($key, $is_build) = @$spec;
        my $value = $data->{$key};
        $value = [] unless defined $value;
        error("'$key' must be an array of strings") unless ref $value eq 'ARRAY';
        my @items;
        for my $item (@$value) {
            error("'$key' must contain only strings") if ref $item;
            my $expr = trim($item);
            error("'$key' contains an empty entry") unless length $expr;
            error("'$key' contains an entry with a newline") if $expr =~ /\n/;
            push @items, $expr;
        }
        if ($is_build) {
            @build_dependencies = @items;
        } else {
            @dependencies = @items;
        }
    }

    return {
        path => $path,
        dir => dirname($path),
        name => $name,
        version => $version,
        dependencies => \@dependencies,
        build_dependencies => \@build_dependencies,
    };
}

sub toml_quote {
    my ($value) = @_;
    my $encoded = to_toml({ x => "$value" });
    $encoded =~ s/\Ax\s*=\s*//;
    $encoded =~ s/\n\z//;
    return $encoded;
}

sub render_array {
    my ($key, $items) = @_;
    return "$key = []\n" unless @$items;
    my $out = "$key = [\n";
    $out .= '  ' . toml_quote($_) . ",\n" for @$items;
    $out .= "]\n";
    return $out;
}

sub render_manifest {
    my ($m) = @_;
    my $out = "# This file is maintained by 'depot'. Run 'depot add' or 'depot remove' to edit it.\n";
    $out .= "# The dependency arrays are top-level keys, so they must appear before [package].\n\n";
    $out .= render_array('dependencies', $m->{dependencies});
    $out .= "\n";
    $out .= render_array('build-dependencies', $m->{build_dependencies});
    $out .= "\n[package]\n";
    $out .= 'name = ' . toml_quote($m->{name}) . "\n";
    $out .= 'version = ' . toml_quote($m->{version}) . "\n";
    return $out;
}

sub save_manifest {
    my ($m) = @_;
    my $path = $m->{path};
    my $dir = dirname($path);
    my $content = render_manifest($m);
    my $tmp = File::Temp->new(
        TEMPLATE => '.Depot.toml.XXXXXX',
        DIR => $dir,
        UNLINK => 0,
    );
    print {$tmp} $content or error("failed to write '$path': $!");
    close $tmp or error("failed to close '$path': $!");
    chmod 0644, $tmp->filename;
    rename $tmp->filename, $path or error("failed to replace '$path': $!");
}

sub write_gitignore {
    my ($dir) = @_;
    my $path = File::Spec->catfile($dir, '.gitignore');
    return if -e $path;
    open my $fh, '>', $path or return;
    print {$fh} "/dist/\n";
    close $fh;
}

# ---------------------------------------------------------------------------
# Dependency expressions

sub validate_dep_expr {
    my ($raw, $is_build) = @_;
    error('dependency expression must be a string') if ref $raw;
    my $expr = trim($raw);
    error('dependency expression cannot be empty') unless length $expr;
    error('dependency expression cannot contain a newline') if $expr =~ /\n/;
    error("add one dependency per argument; do not use commas in '$expr'")
        if $expr =~ /,/;

    my $deps = eval {
        local $SIG{__WARN__} = sub { };
        deps_parse($expr, build_dep => $is_build ? 1 : 0);
    };
    if ($@ || !defined $deps || $deps->is_empty) {
        my $detail = $@ ? ": $@" : '';
        $detail =~ s/\s+\z//;
        error("invalid dependency expression '$expr'$detail");
    }

    if (!$is_build) {
        my $bad;
        deps_iterate($deps, sub {
            my ($dep) = @_;
            if ($dep->{arches}) {
                $bad = 'architecture restrictions are only allowed in build dependencies';
                return 0;
            }
            if ($dep->{restrictions}) {
                $bad = 'build profiles are only allowed in build dependencies';
                return 0;
            }
            if (defined $dep->{archqual} && $dep->{archqual} eq 'native') {
                $bad = ':native is only allowed in build dependencies';
                return 0;
            }
            return 1;
        });
        error("invalid runtime dependency '$expr': $bad") if $bad;
    }

    return $expr;
}

sub validate_manifest_dependencies {
    my ($m, $is_build) = @_;
    my $list = $is_build ? $m->{build_dependencies} : $m->{dependencies};
    validate_dep_expr($_, $is_build) for @$list;
}

sub single_package_name {
    my ($expr, $is_build) = @_;
    my $deps = eval {
        local $SIG{__WARN__} = sub { };
        deps_parse($expr, build_dep => $is_build ? 1 : 0);
    };
    return undef if $@ || !defined $deps || $deps->is_empty;
    my @sub = $deps->get_deps;
    return undef unless @sub == 1;
    my $dep = $sub[0];
    return undef unless ref($dep) eq 'Dpkg::Deps::Simple';
    # Return the package name of a single unqualified dependency expression.
    return undef if $dep->{arches} || $dep->{restrictions} || defined $dep->{archqual};
    return $dep->{package};
}

# ---------------------------------------------------------------------------
# Control files

sub render_equivs_control {
    my ($m) = @_;
    my $control = Dpkg::Control->new(type => CTRL_DEB);
    $control->{Package} = "$m->{name}-deps";
    $control->{Version} = $m->{version};
    $control->{Architecture} = 'all';
    $control->{Depends} = join(', ', @{ $m->{dependencies} }) if @{ $m->{dependencies} };
    $control->{Description} = "dependency metapackage for $m->{name}\nThis package only declares dependencies for a development machine.";
    my $out = $control->output;
    $out .= "\n" unless $out =~ /\n\z/;
    return $out;
}

sub render_source_control {
    my ($m) = @_;
    my $control = Dpkg::Control->new(type => CTRL_TMPL_SRC);
    $control->{Source} = $m->{name};
    $control->{Version} = $m->{version};
    $control->{'Build-Depends'} = join(', ', @{ $m->{build_dependencies} })
        if @{ $m->{build_dependencies} };
    my $out = $control->output;
    $out .= "\n" unless $out =~ /\n\z/;
    return $out;
}

# ---------------------------------------------------------------------------
# Running external tools

sub require_tool {
    my ($cmd, $packages) = @_;
    return if find_command($cmd);
    error("'$cmd' not found; install it with 'sudo apt install $packages'");
}

sub run_tool {
    my ($argv, $cwd, $logbase) = @_;
    my $stdout = "$logbase.stdout";
    my $stderr = "$logbase.stderr";
    status('Running', join(' ', @$argv)) if $VERBOSE;

    my $ok = eval {
        spawn(
            exec => $argv,
            chdir => $cwd,
            env => { TMPDIR => $cwd },
            to_file => $stdout,
            error_to_file => $stderr,
            wait_child => 1,
        );
        1;
    };
    if (!$ok) {
        my $err = $@ || 'unknown error';
        print STDERR slurp($stdout) if -s $stdout;
        print STDERR slurp($stderr) if -s $stderr;
        error("command failed: " . join(' ', @$argv) . "\n$err");
    }
    if ($VERBOSE) {
        print STDERR slurp($stdout) if -s $stdout;
        print STDERR slurp($stderr) if -s $stderr;
    }
}

# ---------------------------------------------------------------------------
# Build helpers

sub build_target {
    my ($m, $target, $outdir, $show_created, $quiet) = @_;
    my $is_build = $target eq 'build';
    my $pkgname = $is_build ? "$m->{name}-build-deps" : "$m->{name}-deps";
    my $start = time();
    $show_created = 1 unless defined $show_created;
    $quiet = 0 unless defined $quiet;

    validate_manifest_dependencies($m, $is_build);
    if ($is_build && !@{ $m->{build_dependencies} }) {
        error("no build dependencies in '$m->{path}'");
    }
    if (!$is_build && !@{ $m->{dependencies} }) {
        warning('no runtime dependencies; the metapackage will not install anything');
    }
    status('Building', "$pkgname v$m->{version}") unless $quiet;

    my $work = tempdir('depot.XXXXXX', TMPDIR => 1, CLEANUP => 1);
    my $control = File::Spec->catfile($work, $is_build ? 'source-control' : 'equivs-control');
    my $logbase = File::Spec->catfile($work, 'build');

    if ($is_build) {
        require_tool('mk-build-deps', 'devscripts equivs');
        write_file($control, render_source_control($m));
        run_tool(['mk-build-deps', $control], $work, $logbase);
    } else {
        require_tool('equivs-build', 'equivs');
        write_file($control, render_equivs_control($m));
        run_tool(['equivs-build', $control], $work, $logbase);
    }

    my @debs;
    find({ no_chdir => 1, wanted => sub {
        push @debs, $File::Find::name if /\.deb\z/;
    } }, $work);
    my $tool = $is_build ? 'mk-build-deps' : 'equivs-build';
    error("'$tool' did not produce a .deb") unless @debs;
    error("'$tool' produced multiple .deb files:\n" . join("\n", @debs)) if @debs > 1;

    make_path($outdir) unless -d $outdir;
    error("failed to create '$outdir'") unless -d $outdir;
    chmod 0755, $outdir;
    my $dest = File::Spec->catfile($outdir, "$pkgname.deb");
    copy($debs[0], $dest) or error("failed to copy '$debs[0]' to '$dest': $!");
    chmod 0644, $dest;

    my $rel = File::Spec->abs2rel($dest, $m->{dir});
    status('Created', $rel) if $show_created && !$quiet;
    my $label = $is_build ? 'build-dependency package' : 'runtime package';
    status('Finished', "$label in " . format_duration(time() - $start)) unless $quiet;
    return $dest;
}

# ---------------------------------------------------------------------------
# Commands

sub cmd_new {
    my ($argv) = @_;
    usage_error('new', 'unexpected arguments') if @$argv > 1;
    my $name = shift @$argv;
    usage_error('new', 'the following required argument was not provided: <NAME>')
        unless defined $name;
    validate_package_name($name);
    my $dir = File::Spec->catdir(getcwd(), $name);
    error("destination '$name' already exists") if -e $dir;
    make_path($dir);
    error("failed to create '$dir'") unless -d $dir;
    my $m = {
        path => File::Spec->catfile($dir, $MANIFEST_NAME),
        dir => $dir,
        name => $name,
        version => '1.0',
        dependencies => [],
        build_dependencies => [],
    };
    save_manifest($m);
    write_gitignore($dir);
    status('Created', "depot package '$name'");
}

sub cmd_init {
    my ($argv) = @_;
    my %opts;
    GetOptionsFromArray($argv, \%opts, 'name=s') or usage_error('init', 'invalid options');
    check_unknown_options($argv, 'init');
    usage_error('init', 'unexpected arguments') if @$argv;
    my $path = File::Spec->catfile(getcwd(), $MANIFEST_NAME);
    error("'$MANIFEST_NAME' already exists") if -e $path;
    my $name = defined $opts{name} ? $opts{name} : basename(getcwd());
    validate_package_name($name);
    my $m = {
        path => $path,
        dir => getcwd(),
        name => $name,
        version => '1.0',
        dependencies => [],
        build_dependencies => [],
    };
    save_manifest($m);
    write_gitignore(getcwd());
    status('Created', "depot package '$name'");
}

sub cmd_add {
    my ($argv) = @_;
    my %opts;
    GetOptionsFromArray($argv, \%opts, 'build', 'dry-run') or usage_error('add', 'invalid options');
    check_unknown_options($argv, 'add');
    usage_error('add', 'the following required argument was not provided: <DEP>...')
        unless @$argv;

    my $m = load_manifest(find_manifest($GLOBAL{'manifest-path'}));
    my $is_build = $opts{build} ? 1 : 0;
    my $list = $is_build ? $m->{build_dependencies} : $m->{dependencies};
    my $section = $is_build ? 'build-dependencies' : 'dependencies';
    my @added;

    for my $raw (@$argv) {
        my $expr = validate_dep_expr($raw, $is_build);
        my $name = single_package_name($expr, $is_build);
        my $replaced = 0;
        my @new;
        for my $existing (@$list) {
            my $existing_name = single_package_name($existing, $is_build);
            if (defined $name && defined $existing_name && $name eq $existing_name) {
                next if $replaced;
                push @new, $expr;
                $replaced = 1;
            } else {
                push @new, $existing;
            }
        }
        if (!$replaced) {
            push @new, $expr unless grep { $_ eq $expr } @new;
        }
        @$list = @new;
        push @added, $expr;
        status('Adding', "$expr to $section");
    }

    if ($opts{'dry-run'}) {
        status('Finished', 'dry run; no changes written');
        return;
    }
    save_manifest($m);
    my $n = scalar @added;
    status('Finished', "added $n " . ($n == 1 ? 'dependency' : 'dependencies'));
}

sub cmd_remove {
    my ($argv) = @_;
    my %opts;
    GetOptionsFromArray($argv, \%opts, 'build', 'dry-run') or usage_error('remove', 'invalid options');
    check_unknown_options($argv, 'remove');
    usage_error('remove', 'the following required argument was not provided: <DEP>...')
        unless @$argv;

    my $m = load_manifest(find_manifest($GLOBAL{'manifest-path'}));
    my $is_build = $opts{build} ? 1 : 0;
    my $list = $is_build ? $m->{build_dependencies} : $m->{dependencies};
    my $section = $is_build ? 'build-dependencies' : 'dependencies';
    my @removed;

    for my $raw (@$argv) {
        my $arg = trim($raw);
        my @new;
        my $found = 0;
        for my $existing (@$list) {
            my $match = $existing eq $arg ? 1 : 0;
            if (!$match) {
                my $existing_name = single_package_name($existing, $is_build);
                $match = 1 if defined $existing_name && $existing_name eq $arg;
            }
            if ($match) {
                push @removed, $existing;
                $found++;
            } else {
                push @new, $existing;
            }
        }
        error("package '$arg' not found in $section") unless $found;
        @$list = @new;
        status('Removing', "$arg from $section");
    }

    if ($opts{'dry-run'}) {
        status('Finished', 'dry run; no changes written');
        return;
    }
    save_manifest($m);
    my $n = scalar @removed;
    status('Finished', "removed $n " . ($n == 1 ? 'dependency' : 'dependencies'));
}

sub cmd_list {
    my ($argv) = @_;
    my %opts;
    GetOptionsFromArray($argv, \%opts, 'build', 'all') or usage_error('list', 'invalid options');
    check_unknown_options($argv, 'list');
    usage_error('list', 'unexpected arguments') if @$argv;
    my $m = load_manifest(find_manifest($GLOBAL{'manifest-path'}));
    if ($opts{all}) {
        print "[dependencies]\n";
        print "$_\n" for @{ $m->{dependencies} };
        print "\n[build-dependencies]\n";
        print "$_\n" for @{ $m->{build_dependencies} };
        return;
    }
    my $items = $opts{build} ? $m->{build_dependencies} : $m->{dependencies};
    print "$_\n" for @$items;
}

sub print_tree {
    my ($m, $is_build) = @_;
    my $label = $is_build ? "$m->{name}-build-deps" : "$m->{name}-deps";
    print "$label v$m->{version}\n";
    my $items = $is_build ? $m->{build_dependencies} : $m->{dependencies};
    for my $i (0 .. $#$items) {
        my $branch = $i == $#$items ? '└──' : '├──';
        print "$branch $items->[$i]\n";
    }
}

sub cmd_tree {
    my ($argv) = @_;
    my %opts;
    GetOptionsFromArray($argv, \%opts, 'build', 'all') or usage_error('tree', 'invalid options');
    check_unknown_options($argv, 'tree');
    usage_error('tree', 'unexpected arguments') if @$argv;
    my $m = load_manifest(find_manifest($GLOBAL{'manifest-path'}));
    if ($opts{all}) {
        print_tree($m, 0);
        print "\n";
        print_tree($m, 1);
        return;
    }
    print_tree($m, $opts{build} ? 1 : 0);
}

sub cmd_build {
    my ($argv) = @_;
    my %opts;
    GetOptionsFromArray($argv, \%opts, 'build', 'build-deps', 'all')
        or usage_error('build', 'invalid options');
    check_unknown_options($argv, 'build');
    usage_error('build', 'unexpected arguments') if @$argv;
    my $m = load_manifest(find_manifest($GLOBAL{'manifest-path'}));
    my @targets = target_list(\%opts);
    for my $target (@targets) {
        build_target($m, $target, File::Spec->catdir($m->{dir}, 'dist'));
    }
}

sub cmd_install {
    my ($argv) = @_;
    my %opts;
    GetOptionsFromArray($argv, \%opts,
        'build', 'build-deps', 'all', 'dry-run',
        'no-install-recommends', 'no-sudo')
        or usage_error('install', 'invalid options');
    check_unknown_options($argv, 'install');
    usage_error('install', 'unexpected arguments') if @$argv;

    my $m = load_manifest(find_manifest($GLOBAL{'manifest-path'}));
    my @targets = target_list(\%opts);

    for my $target (@targets) {
        my $is_build = $target eq 'build';
        my $pkgname = $is_build ? "$m->{name}-build-deps" : "$m->{name}-deps";
        my $dist = File::Spec->catdir($m->{dir}, 'dist');
        my $deb = build_target($m, $target, $dist);

        my @cmd = ('apt-get');
        push @cmd, '-s' if $opts{'dry-run'};
        push @cmd, 'install', '-y';
        push @cmd, '--no-install-recommends' if $opts{'no-install-recommends'};
        push @cmd, $deb;

        if (!$opts{'dry-run'} && $> != 0 && !$opts{'no-sudo'}) {
            if (find_command('sudo')) {
                unshift @cmd, 'sudo';
            } else {
                error("installing packages requires root; run 'sudo apt-get install -y $deb'");
            }
        }

        status('Installing', "$pkgname v$m->{version}");
        my $ok = eval {
            spawn(exec => \@cmd, chdir => $m->{dir}, wait_child => 1);
            1;
        };
        error("failed to install '$pkgname'") unless $ok;
        status('Finished', $opts{'dry-run'} ? 'dry run' : 'installation');
    }
}

sub cmd_check {
    my ($argv) = @_;
    my %opts;
    GetOptionsFromArray($argv, \%opts, 'build', 'build-deps', 'all')
        or usage_error('check', 'invalid options');
    check_unknown_options($argv, 'check');
    usage_error('check', 'unexpected arguments') if @$argv;

    my $m = load_manifest(find_manifest($GLOBAL{'manifest-path'}));
    my @targets = target_list(\%opts);
    my $tmp = tempdir('depot-check.XXXXXX', TMPDIR => 1, CLEANUP => 1);

    for my $target (@targets) {
        my $is_build = $target eq 'build';
        my $pkgname = $is_build ? "$m->{name}-build-deps" : "$m->{name}-deps";
        my $start = time();
        status('Checking', "$pkgname v$m->{version}");
        my $deb = build_target($m, $target, $tmp, 0, 1);

        my $stdout = File::Spec->catfile($tmp, 'check.stdout');
        my $stderr = File::Spec->catfile($tmp, 'check.stderr');
        my $ok = eval {
            spawn(
                exec => ['apt-get', '-s', 'install', $deb],
                chdir => $m->{dir},
                to_file => $stdout,
                error_to_file => $stderr,
                wait_child => 1,
            );
            1;
        };
        if (!$ok) {
            print STDERR slurp($stdout) if -s $stdout;
            print STDERR slurp($stderr) if -s $stderr;
            error("check failed for '$pkgname'");
        }
        status('Finished', 'check in ' . format_duration(time() - $start));
    }
}

sub cmd_clean {
    my ($argv) = @_;
    usage_error('clean', 'unexpected arguments') if @$argv;
    my $m = load_manifest(find_manifest($GLOBAL{'manifest-path'}));
    my $dist = File::Spec->catdir($m->{dir}, 'dist');
    my $rel = File::Spec->abs2rel($dist, $m->{dir});
    if (-d $dist) {
        remove_tree($dist, { error => \my $err });
        error("failed to remove '$dist'") if $err && @$err;
        status('Removed', $rel);
    } else {
        status('Removed', "$rel (not found)");
    }
}

sub cmd_show {
    my ($argv) = @_;
    my %opts;
    GetOptionsFromArray($argv, \%opts, 'build', 'build-deps')
        or usage_error('show', 'invalid options');
    check_unknown_options($argv, 'show');
    usage_error('show', 'unexpected arguments') if @$argv;
    my $m = load_manifest(find_manifest($GLOBAL{'manifest-path'}));
    my $is_build = $opts{build} || $opts{'build-deps'};
    print $is_build ? render_source_control($m) : render_equivs_control($m);
}

sub target_list {
    my ($opts) = @_;
    return ('runtime', 'build') if $opts->{all};
    return ('build') if $opts->{build} || $opts->{'build-deps'};
    return ('runtime');
}

# ---------------------------------------------------------------------------
# Main

my @argv = @ARGV;
GetOptionsFromArray(\@argv, \%GLOBAL,
    'manifest-path|p=s',
    'verbose|v',
    'quiet|q',
    'color=s',
    'help|h',
    'version|V',
) or usage_error(undef, 'invalid global options');

$QUIET = $GLOBAL{quiet} ? 1 : 0;
$VERBOSE = $GLOBAL{verbose} ? 1 : 0;
$COLOR = defined $GLOBAL{color} ? $GLOBAL{color} : 'auto';
error("invalid --color value '$COLOR'; expected auto, always, or never")
    unless $COLOR =~ /\A(?:auto|always|never)\z/;

if ($GLOBAL{version}) {
    print "depot $VERSION\n";
    exit 0;
}

my $command = shift @argv;
if (!defined $command) {
    print global_help();
    exit 0;
}
if ($command =~ /\A-/) {
    usage_error(undef, "unknown option: '$command'");
}
if ($command eq 'help') {
    my $topic = shift @argv;
    print defined $topic ? command_help($topic) : global_help();
    exit 0;
}
if ($command eq 'version') {
    usage_error('version', 'unexpected arguments') if @argv;
    print "depot $VERSION\n";
    exit 0;
}
if ($GLOBAL{help}) {
    print command_help($command);
    exit 0;
}

my %dispatch = (
    new => \&cmd_new,
    init => \&cmd_init,
    add => \&cmd_add,
    remove => \&cmd_remove,
    list => \&cmd_list,
    tree => \&cmd_tree,
    build => \&cmd_build,
    install => \&cmd_install,
    check => \&cmd_check,
    clean => \&cmd_clean,
    show => \&cmd_show,
);

my $func = $dispatch{$command};
error("no such command: '$command'") unless defined $func;
$func->(\@argv);
exit 0;
