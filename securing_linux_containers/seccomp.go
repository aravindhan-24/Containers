package main

import (
	"fmt"
	"os"
	"syscall"

	libseccomp "github.com/seccomp/libseccomp-golang"
)

func applySeccomp() error {
	filter, err := libseccomp.NewFilter(libseccomp.ActAllow)
	if err != nil {
		return fmt.Errorf("creating filter: %w", err)
	}
	defer filter.Release()

	blocked := []string{
		"init_module", "finit_module", "delete_module",
		"reboot",
		"kexec_load", "kexec_file_load",
		"unshare", "setns",
		"ptrace",
		"perf_event_open",
		"pivot_root",
		"syslog",
		"acct",
		"bpf","mount","umount2",
		"iopl", "ioperm",
		"settimeofday", "adjtimex", "clock_adjtime",
	}

	for _, name := range blocked {
		id, err := libseccomp.GetSyscallFromName(name)
		if err != nil {
			fmt.Fprintf(os.Stderr, "warning: unknown syscall %q, skipping\n", name)
			continue
		}
		if err := filter.AddRule(id, libseccomp.ActErrno.SetReturnCode(int16(syscall.EPERM))); err != nil {
			return fmt.Errorf("adding rule for %s: %w", name, err)
		}
	}

	if err := filter.Load(); err != nil {
		return fmt.Errorf("loading filter: %w", err)
	}
	return nil
}

func main() {
	if len(os.Args) < 2 {
		fmt.Fprintf(os.Stderr, "usage: %s <command> [args...]\n", os.Args[0])
		os.Exit(1)
	}

	command := os.Args[1]
	args := os.Args[1:]

	if err := applySeccomp(); err != nil {
		fmt.Fprintf(os.Stderr, "seccomp: %v\n", err)
		os.Exit(1)
	}

	if err := syscall.Exec(command, args, os.Environ()); err != nil {
		fmt.Fprintf(os.Stderr, "exec: %v\n", err)
		os.Exit(1)
	}
}
