use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Spec;
use File::Path qw(make_path);
use File::Basename qw(dirname);
use Cwd qw(getcwd abs_path);
use Capture::Tiny qw(capture);
use Dpkg::Path qw(find_command);

plan skip_all => 'equivs-build and mk-build-deps are required'
    unless find_command('equivs-build') && find_command('mk-build-deps');

my $ROOT = abs_path(File::Spec->catdir(dirname(__FILE__), '..'));
my $DEPOT = File::Spec->catfile($ROOT, 'depot.pl');

sub run_cmd {
    my ($cwd, @args) = @_;
    my $old = getcwd();
    chdir $cwd or die "chdir $cwd: $!";
    my ($stdout, $stderr) = capture {
        system(@args);
    };
    my $exit = $? >> 8;
    chdir $old or die "chdir $old: $!";
    return ($exit, $stdout, $stderr);
}

sub run_depot {
    my ($cwd, @args) = @_;
    return run_cmd($cwd, $^X, $DEPOT, @args);
}

my $tmp = tempdir('depot-integration.XXXXXX', TMPDIR => 1, CLEANUP => 1);
my $project = "$tmp/demo";

my ($exit, $out, $err) = run_depot($tmp, 'new', 'demo');
is($exit, 0, 'new exits 0');

($exit, $out, $err) = run_depot($project, 'add', 'bash');
is($exit, 0, 'add runtime dependency exits 0');

($exit, $out, $err) = run_depot($project, 'add', '--build', 'cmake');
is($exit, 0, 'add build dependency exits 0');

($exit, $out, $err) = run_depot($project, 'build');
is($exit, 0, 'real runtime build exits 0') or diag($err);
my $runtime_deb = "$project/dist/demo-deps.deb";
ok(-f $runtime_deb, 'runtime deb exists') or diag($err);

($exit, $out, $err) = run_cmd($project, 'dpkg-deb', '--field', $runtime_deb, 'Package');
is($exit, 0, 'dpkg-deb reads the runtime package');
like($out, qr/^demo-deps$/m, 'runtime package name');

($exit, $out, $err) = run_cmd($project, 'dpkg-deb', '--field', $runtime_deb, 'Depends');
is($exit, 0, 'dpkg-deb reads the runtime dependencies');
like($out, qr/^bash$/m, 'runtime package depends on bash');

($exit, $out, $err) = run_depot($project, 'build', '--build-deps');
is($exit, 0, 'real build-dependency build exits 0') or diag($err);
my $build_deb = "$project/dist/demo-build-deps.deb";
ok(-f $build_deb, 'build-dependency deb exists') or diag($err);

($exit, $out, $err) = run_cmd($project, 'dpkg-deb', '--field', $build_deb, 'Depends');
is($exit, 0, 'dpkg-deb reads the build dependencies');
like($out, qr/build-essential/, 'build-dependency package includes build-essential');
like($out, qr/cmake/, 'build-dependency package depends on cmake');

($exit, $out, $err) = run_depot($project, 'check');
is($exit, 0, 'check exits 0') or diag($err);

($exit, $out, $err) = run_depot($project, 'install', '--dry-run');
is($exit, 0, 'install --dry-run exits 0') or diag($err);

($exit, $out, $err) = run_depot($project, 'clean');
is($exit, 0, 'clean exits 0');
ok(!-d "$project/dist", 'clean removes dist');

done_testing();
