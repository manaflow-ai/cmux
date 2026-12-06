use std::ffi::CString;
use std::io;
use std::os::fd::RawFd;
use std::ptr;

/// Options for spawning a real POSIX PTY child process.
#[derive(Debug, Clone)]
pub struct PtySpawnSpec {
    pub program: String,
    pub args: Vec<String>,
    pub cwd: Option<String>,
    pub env: Vec<(String, String)>,
    pub cols: u16,
    pub rows: u16,
}

impl Default for PtySpawnSpec {
    fn default() -> Self {
        let shell = std::env::var("SHELL").unwrap_or_else(|_| "/bin/sh".to_string());
        Self {
            program: shell,
            args: Vec::new(),
            cwd: None,
            env: vec![("TERM".to_string(), "xterm-256color".to_string())],
            cols: 80,
            rows: 24,
        }
    }
}

/// Live POSIX PTY handle owning the master fd and child PID.
pub struct PtyProcess {
    master_fd: RawFd,
    child_pid: libc::pid_t,
    reaped: bool,
    exit_code: Option<i32>,
}

impl PtyProcess {
    /// Allocate a PTY pair via `openpty`, fork safely with pre-allocated C strings,
    /// attach the controlling terminal, and exec the target program.
    pub fn spawn(spec: &PtySpawnSpec) -> io::Result<Self> {
        let prog_c = CString::new(spec.program.as_str())
            .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "program contains NUL"))?;

        let mut argv_c = Vec::with_capacity(spec.args.len() + 1);
        argv_c.push(prog_c.clone());
        for arg in &spec.args {
            argv_c
                .push(CString::new(arg.as_str()).map_err(|_| {
                    io::Error::new(io::ErrorKind::InvalidInput, "arg contains NUL")
                })?);
        }
        let mut argv_ptrs: Vec<*const libc::c_char> = argv_c.iter().map(|s| s.as_ptr()).collect();
        argv_ptrs.push(ptr::null());

        let cwd_c = match &spec.cwd {
            Some(c) => Some(
                CString::new(c.as_str())
                    .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "cwd contains NUL"))?,
            ),
            None => None,
        };

        let mut env_pairs = Vec::with_capacity(spec.env.len());
        for (k, v) in &spec.env {
            let ck = CString::new(k.as_str())
                .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "env key contains NUL"))?;
            let cv = CString::new(v.as_str())
                .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "env val contains NUL"))?;
            env_pairs.push((ck, cv));
        }

        let mut master: RawFd = -1;
        let mut slave: RawFd = -1;
        let rc = unsafe {
            libc::openpty(
                &mut master,
                &mut slave,
                ptr::null_mut(),
                ptr::null_mut(),
                ptr::null_mut(),
            )
        };
        if rc != 0 {
            return Err(io::Error::last_os_error());
        }

        set_cloexec(master);
        set_winsize(master, spec.cols.max(1), spec.rows.max(1))?;

        let pid = unsafe { libc::fork() };
        if pid < 0 {
            let err = io::Error::last_os_error();
            unsafe {
                libc::close(master);
                libc::close(slave);
            }
            return Err(err);
        }

        if pid == 0 {
            unsafe {
                libc::close(master);
                libc::setsid();
                libc::ioctl(slave, libc::TIOCSCTTY as _, 0 as libc::c_int);
                libc::dup2(slave, libc::STDIN_FILENO);
                libc::dup2(slave, libc::STDOUT_FILENO);
                libc::dup2(slave, libc::STDERR_FILENO);
                if slave > 2 {
                    libc::close(slave);
                }
                if let Some(dir) = &cwd_c {
                    let _ = libc::chdir(dir.as_ptr());
                }
                for (k, v) in &env_pairs {
                    libc::setenv(k.as_ptr(), v.as_ptr(), 1);
                }
                libc::execvp(prog_c.as_ptr(), argv_ptrs.as_ptr());
                libc::_exit(127);
            }
        }

        unsafe {
            libc::close(slave);
        }
        set_nonblocking(master)?;

        Ok(Self {
            master_fd: master,
            child_pid: pid,
            reaped: false,
            exit_code: None,
        })
    }

    pub fn master_fd(&self) -> RawFd {
        self.master_fd
    }

    pub fn child_pid(&self) -> libc::pid_t {
        self.child_pid
    }

    /// Write raw bytes to the PTY master fd.
    pub fn write_all(&self, mut data: &[u8]) -> io::Result<()> {
        while !data.is_empty() {
            let n = unsafe {
                libc::write(
                    self.master_fd,
                    data.as_ptr() as *const libc::c_void,
                    data.len(),
                )
            };
            if n > 0 {
                data = &data[n as usize..];
            } else if n < 0 {
                let err = io::Error::last_os_error();
                if err.kind() == io::ErrorKind::Interrupted {
                    continue;
                }
                if err.kind() == io::ErrorKind::WouldBlock {
                    let mut pfd = libc::pollfd {
                        fd: self.master_fd,
                        events: libc::POLLOUT,
                        revents: 0,
                    };
                    unsafe {
                        libc::poll(&mut pfd, 1, 50);
                    }
                    continue;
                }
                return Err(err);
            } else {
                return Err(io::Error::new(
                    io::ErrorKind::WriteZero,
                    "PTY write returned 0",
                ));
            }
        }
        Ok(())
    }

    /// Resize the PTY window and deliver `SIGWINCH` to the foreground process group.
    pub fn resize(&self, cols: u16, rows: u16) -> io::Result<()> {
        set_winsize(self.master_fd, cols.max(1), rows.max(1))?;
        unsafe {
            libc::kill(-self.child_pid, libc::SIGWINCH);
        }
        Ok(())
    }

    /// Non-blocking poll to reap child exit status if already exited.
    pub fn try_wait(&mut self) -> Option<i32> {
        if self.reaped {
            return self.exit_code;
        }
        let mut status: libc::c_int = 0;
        let res = unsafe { libc::waitpid(self.child_pid, &mut status, libc::WNOHANG) };
        if res == self.child_pid {
            self.reaped = true;
            self.exit_code = Some(decode_wait_status(status));
            return self.exit_code;
        }
        None
    }

    /// Terminate the child process group gracefully (`SIGHUP` then `SIGKILL`) and reap it.
    pub fn terminate_and_reap(&mut self) -> Option<i32> {
        if self.reaped {
            return self.exit_code;
        }
        unsafe {
            libc::kill(-self.child_pid, libc::SIGHUP);
            libc::kill(self.child_pid, libc::SIGTERM);
        }
        for _ in 0..20 {
            if let Some(code) = self.try_wait() {
                return Some(code);
            }
            std::thread::sleep(std::time::Duration::from_millis(10));
        }
        unsafe {
            libc::kill(-self.child_pid, libc::SIGKILL);
            libc::kill(self.child_pid, libc::SIGKILL);
        }
        let mut status: libc::c_int = 0;
        let res = unsafe { libc::waitpid(self.child_pid, &mut status, 0) };
        self.reaped = true;
        if res == self.child_pid {
            self.exit_code = Some(decode_wait_status(status));
        }
        self.exit_code
    }
}

impl Drop for PtyProcess {
    fn drop(&mut self) {
        let _ = self.terminate_and_reap();
        if self.master_fd >= 0 {
            unsafe {
                libc::close(self.master_fd);
            }
            self.master_fd = -1;
        }
    }
}

fn decode_wait_status(status: libc::c_int) -> i32 {
    if libc::WIFEXITED(status) {
        libc::WEXITSTATUS(status)
    } else if libc::WIFSIGNALED(status) {
        128 + libc::WTERMSIG(status)
    } else {
        -1
    }
}

fn set_winsize(fd: RawFd, cols: u16, rows: u16) -> io::Result<()> {
    let ws = libc::winsize {
        ws_row: rows,
        ws_col: cols,
        ws_xpixel: 0,
        ws_ypixel: 0,
    };
    let rc = unsafe { libc::ioctl(fd, libc::TIOCSWINSZ as _, &ws) };
    if rc != 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

fn set_nonblocking(fd: RawFd) -> io::Result<()> {
    let flags = unsafe { libc::fcntl(fd, libc::F_GETFL) };
    if flags < 0 {
        return Err(io::Error::last_os_error());
    }
    let rc = unsafe { libc::fcntl(fd, libc::F_SETFL, flags | libc::O_NONBLOCK) };
    if rc < 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

fn set_cloexec(fd: RawFd) {
    let flags = unsafe { libc::fcntl(fd, libc::F_GETFD) };
    if flags >= 0 {
        unsafe {
            libc::fcntl(fd, libc::F_SETFD, flags | libc::FD_CLOEXEC);
        }
    }
}
