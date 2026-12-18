use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Spec;
use File::Path qw(make_path);
use File::Basename qw(dirname);
use Cwd qw(getcwd abs_path);
use Capture::Tiny qw(capture);
use TOML::Tiny qw(from_toml);

my $ROOT = abs_path(File::Spec->catdir(dirname(__FILE__), '..'));
my $DEPOT = File::Spec->catfile($ROOT, 'depot.pl');

sub run_depot {
    my ($cwd, $env, @args) = @_;
    my $old = getcwd();
    chdir $cwd or die "chdir $cwd: $!";
    local %ENV = (%ENV, %{ $env || {} });
    my ($stdout, $stderr) = capture {
        system($^X, $DEPOT, @args);
    };
    my $exit = $? >> 8;
    chdir $old or die "chdir $old: $!";
    return ($exit, $stdout, $stderr);
}

sub load_toml {
    my ($path) = @_;
    open my $fh, '<:encoding(UTF-8)', $path or die "open $path: $!";
    local $/;
    my $content = <$fh>;
    close $fh;
    my ($data, $err) = from_toml($content);
    die "parse $path: $err" if $err;
    return $data;
}

sub write_file {
    my ($path, $content) = @_;
    open my $fh, '>', $path or die "open $path: $!";
    print {$fh} $content;
    close $fh;
}

my $tmp = tempdir('depot-test.XXXXXX', TMPDIR => 1, CLEANUP => 1);

# new
my ($exit, $out, $err) = run_depot($tmp, {}, 'new', 'demo');
is($exit, 0, 'new exits 0');
like($err, qr/Created depot package 'demo'/, 'new reports the package');
ok(-f "$tmp/demo/Depot.toml", 'new creates Depot.toml');

my $data = load_toml("$tmp/demo/Depot.toml");
is($data->{package}{name}, 'demo', 'package name is stored');
is_deeply($data->{dependencies}, [], 'runtime dependencies start empty');
is_deeply($data->{'build-dependencies'}, [], 'build dependencies start empty');

# add
($exit, $out, $err) = run_depot("$tmp/demo", {}, 'add', 'bash', 'coreutils (>= 9.0)');
is($exit, 0, 'add exits 0');
$data = load_toml("$tmp/demo/Depot.toml");
is_deeply($data->{dependencies}, ['bash', 'coreutils (>= 9.0)'], 'runtime dependencies are added');

($exit, $out, $err) = run_depot("$tmp/demo", {}, 'add', '--build', 'cmake', 'libfoo-dev');
is($exit, 0, 'add --build exits 0');
$data = load_toml("$tmp/demo/Depot.toml");
is_deeply($data->{'build-dependencies'}, ['cmake', 'libfoo-dev'], 'build dependencies are added');

# list
($exit, $out, $err) = run_depot("$tmp/demo", {}, 'list');
is($exit, 0, 'list exits 0');
is($out, "bash\ncoreutils (>= 9.0)\n", 'list prints runtime dependencies');

# tree
($exit, $out, $err) = run_depot("$tmp/demo", {}, 'tree');
is($exit, 0, 'tree exits 0');
like($out, qr/^demo-deps v1\.0\n/m, 'tree prints the runtime root');
like($out, qr/├── bash/, 'tree prints a branch');
($exit, $out, $err) = run_depot("$tmp/demo", {}, 'tree', '--all');
like($out, qr/demo-build-deps v1\.0/, 'tree --all prints the build root');

# add replaces a plain entry with a version constraint
($exit, $out, $err) = run_depot("$tmp/demo", {}, 'add', 'bash (>= 5.0)');
is($exit, 0, 'add with a version exits 0');
$data = load_toml("$tmp/demo/Depot.toml");
is_deeply($data->{dependencies}, ['bash (>= 5.0)', 'coreutils (>= 9.0)'],
    'add replaces the existing plain entry');

# show
($exit, $out, $err) = run_depot("$tmp/demo", {}, 'show');
is($exit, 0, 'show exits 0');
like($out, qr/^Package: demo-deps$/m, 'show prints the package');
like($out, qr/^Depends: bash \(>= 5\.0\), coreutils \(>= 9\.0\)$/m, 'show prints runtime dependencies');

($exit, $out, $err) = run_depot("$tmp/demo", {}, 'show', '--build-deps');
is($exit, 0, 'show --build-deps exits 0');
like($out, qr/^Source: demo$/m, 'show prints the source');
like($out, qr/^Build-Depends: cmake, libfoo-dev$/m, 'show prints build dependencies');

# remove
($exit, $out, $err) = run_depot("$tmp/demo", {}, 'remove', 'bash');
is($exit, 0, 'remove by name exits 0');
$data = load_toml("$tmp/demo/Depot.toml");
is_deeply($data->{dependencies}, ['coreutils (>= 9.0)'], 'remove by name deletes the entry');

($exit, $out, $err) = run_depot("$tmp/demo", {}, 'remove', 'nope');
is($exit, 1, 'remove of a missing package exits 1');
like($err, qr/not found/, 'remove reports a missing package');

# validation
($exit, $out, $err) = run_depot("$tmp/demo", {}, 'add', '!!!');
is($exit, 1, 'invalid dependency exits 1');
like($err, qr/invalid dependency expression/, 'invalid dependency reports an error');

($exit, $out, $err) = run_depot("$tmp/demo", {}, 'add', 'foo [amd64]');
is($exit, 1, 'runtime architecture restriction exits 1');
like($err, qr/architecture restrictions/, 'runtime architecture restriction reports an error');

($exit, $out, $err) = run_depot("$tmp/demo", {}, 'add', '--build', 'debhelper:native');
is($exit, 0, 'build dependency with :native is accepted');
$data = load_toml("$tmp/demo/Depot.toml");
is_deeply($data->{'build-dependencies'}, ['cmake', 'libfoo-dev', 'debhelper:native'],
    'build dependency with :native is stored verbatim');

# help and version
($exit, $out, $err) = run_depot($tmp, {}, '--version');
is($exit, 0, '--version exits 0');
is($out, "depot 0.2.0\n", '--version prints the version');

($exit, $out, $err) = run_depot($tmp, {}, '--help');
is($exit, 0, '--help exits 0');
like($out, qr/^Usage: depot/m, '--help prints usage');

($exit, $out, $err) = run_depot($tmp, {}, 'help', 'add');
is($exit, 0, 'help add exits 0');
like($out, qr/^Usage: depot add/m, 'help add prints command usage');

# init, upward search, manifest path
my $project = "$tmp/project";
make_path("$project/sub");
($exit, $out, $err) = run_depot($project, {}, 'init', '--name', 'cli-demo');
is($exit, 0, 'init exits 0');
ok(-f "$project/Depot.toml", 'init creates Depot.toml');

($exit, $out, $err) = run_depot("$project/sub", {}, 'add', 'bash');
is($exit, 0, 'add from a subdirectory finds the parent manifest');

($exit, $out, $err) = run_depot($tmp, {}, '--manifest-path', 'project/Depot.toml', 'list');
is($exit, 0, '--manifest-path exits 0');
is($out, "bash\n", '--manifest-path reads the project');

($exit, $out, $err) = run_depot($project, {}, 'init');
is($exit, 1, 'init refuses to overwrite an existing manifest');
like($err, qr/already exists/, 'init reports the existing manifest');

# new refuses an existing directory
($exit, $out, $err) = run_depot($tmp, {}, 'new', 'demo');
is($exit, 1, 'new refuses an existing directory');
like($err, qr/already exists/, 'new reports the existing directory');

# build with fake tools
my $fake = "$tmp/fakebin";
make_path($fake);
write_file("$fake/equivs-build", <<'EOF');
#!/bin/sh
control="$1"
pkg=$(sed -n 's/^Package: //p' "$control" | head -1)
printf 'fake deb for %s\n' "$pkg" > "$TMPDIR/$pkg.deb"
EOF
write_file("$fake/mk-build-deps", <<'EOF');
#!/bin/sh
control="$1"
src=$(sed -n 's/^Source: //p' "$control" | head -1)
printf 'fake deb for %s\n' "$src" > "$TMPDIR/$src-build-deps.deb"
EOF
chmod 0755, "$fake/equivs-build", "$fake/mk-build-deps";

my $env = { PATH => "$fake:$ENV{PATH}" };
($exit, $out, $err) = run_depot("$tmp/demo", $env, 'build');
is($exit, 0, 'build exits 0');
ok(-f "$tmp/demo/dist/demo-deps.deb", 'build creates the runtime deb');

($exit, $out, $err) = run_depot("$tmp/demo", $env, 'build', '--build-deps');
is($exit, 0, 'build --build-deps exits 0');
ok(-f "$tmp/demo/dist/demo-build-deps.deb", 'build creates the build-dependency deb');

($exit, $out, $err) = run_depot("$tmp/demo", $env, 'clean');
is($exit, 0, 'clean exits 0');
ok(!-d "$tmp/demo/dist", 'clean removes dist');

# quiet
($exit, $out, $err) = run_depot("$tmp/demo", {}, '-q', 'list');
is($exit, 0, 'quiet list exits 0');
is($out, "coreutils (>= 9.0)\n", 'quiet list still prints data');
is($err, '', 'quiet list does not print status');

done_testing();
