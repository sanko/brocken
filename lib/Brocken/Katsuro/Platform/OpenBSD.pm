use v5.42;
use feature qw[class];
no warnings qw[experimental::class];
class Brocken::Katsuro::Platform::OpenBSD v0.0.1 : isa(Brocken::Katsuro::Platform::BSD) {
    method is_openbsd()      {1}
    method libc_name()       {'libc.so.98.1'}
    method libpthread_name() {'libpthread.so'}
    method interpreter()     {'/usr/libexec/ld.so'}
    method errno_location_name() {'__errno'}

    # OpenBSD does not install libgcc_s: its base libc++abi carries the libunwind sources, so it is the library that
    # exports `_Unwind_*` and `__gxx_personality_v0`. The soname changes with each libc++ import, so read it from the
    # installed file instead of hardcoding a major. The unversioned name is only a cross-link fallback.
    method unwind_library_name() {
        state $name;
        return $name if defined $name;
        require Brocken::Jenny::Linker::ELF64;
        for my $path ( sort glob '/usr/lib/libc++abi.so.*' ) {
            next if $path =~ /\.(?:a|la|debug)\z/;
            my $soname = Brocken::Jenny::Linker::ELF64::_elf_soname($path);
            return $name = $soname if defined $soname && length $soname;
        }
        return $name = 'libc++abi.so';
    }

    # OpenBSD uses its own syscall numbering lineage (derived from 4.4BSD with local changes).
    # Key difference from FreeBSD: mmap=197 (not 477). Other common syscalls share numbers across all BSDs on x86_64.
    method syscalls() {
        return {
            x86_64 => {
                write     => 4,
                read      => 3,
                open      => 5,
                close     => 6,
                exit      => 1,
                fork      => 2,
                getpid    => 20,
                wait4     => 7,
                mmap      => 197,
                nanosleep => 240,
                brk       => 45
            },
            aarch64 => {
                write     => 4,
                read      => 3,
                open      => 5,
                close     => 6,
                exit      => 1,
                fork      => 2,
                getpid    => 20,
                wait4     => 7,
                mmap      => 197,
                nanosleep => 240,
                brk       => 45
            },
            riscv64 => {
                write     => 4,
                read      => 3,
                open      => 5,
                close     => 6,
                exit      => 1,
                fork      => 2,
                getpid    => 20,
                wait4     => 7,
                mmap      => 197,
                nanosleep => 240,
                brk       => 45
            },
        };
    }
} 1;
