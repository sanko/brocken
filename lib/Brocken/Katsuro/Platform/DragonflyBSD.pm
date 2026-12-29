use v5.42;
use feature qw[class];
no warnings qw[experimental::class];
class Brocken::Katsuro::Platform::DragonflyBSD v0.0.1 : isa(Brocken::Katsuro::Platform::BSD) {
    method is_dragonflybsd()         {1}
    method libc_name()               {'libc.so.8'}
    method libpthread_name()         {'libthread_xu.so.2'}
    method interpreter()             {'/libexec/ld-elf.so.2'}
    method exit_name()               {'exit'}
    method errno_location_name()     {'__errno_location'}
    method needs_sched_setaffinity() {1}
} 1;
