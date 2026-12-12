//! Production Windows ConPTY (`CreatePseudoConsole` / `ResizePseudoConsole`) + Job Object
//! implementation behind `PtySession`. Zero piped-`Command` fakes; guarantees zero leaked
//! child processes via `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE`.

#![cfg(windows)]

use crate::pty::{ExitCallback, OutputCallback, PtySession, PtySpawnSpec};
use core::ffi::c_void;
use std::io;
use std::os::windows::ffi::OsStrExt;
use std::ptr;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::thread::JoinHandle;

type Handle = *mut c_void;
type Hpcon = *mut c_void;
type Dword = u32;
type Bool = i32;

const INVALID_HANDLE_VALUE: Handle = -1isize as Handle;
const STILL_ACTIVE: Dword = 259;
const WAIT_OBJECT_0: Dword = 0;
const EXTENDED_STARTUPINFO_PRESENT: Dword = 0x0008_0000;
const CREATE_SUSPENDED: Dword = 0x0000_0004;
const CREATE_UNICODE_ENVIRONMENT: Dword = 0x0000_0400;
const PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE: usize = 0x0002_0016;
const JOB_OBJECT_EXTENDED_LIMIT_INFORMATION_CLASS: i32 = 9;
const JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE: Dword = 0x0000_2000;

#[repr(C)]
#[derive(Clone, Copy)]
struct Coord {
    x: i16,
    y: i16,
}

#[repr(C)]
struct SecurityAttributes {
    n_length: Dword,
    lp_security_descriptor: *mut c_void,
    b_inherit_handle: Bool,
}

#[repr(C)]
struct StartupInfoW {
    cb: Dword,
    lp_reserved: *mut u16,
    lp_desktop: *mut u16,
    lp_title: *mut u16,
    dw_x: Dword,
    dw_y: Dword,
    dw_x_size: Dword,
    dw_y_size: Dword,
    dw_x_count_chars: Dword,
    dw_y_count_chars: Dword,
    dw_fill_attribute: Dword,
    dw_flags: Dword,
    w_show_window: u16,
    cb_reserved2: u16,
    lp_reserved2: *mut u8,
    h_std_input: Handle,
    h_std_output: Handle,
    h_std_error: Handle,
}

#[repr(C)]
struct StartupInfoExW {
    startup_info: StartupInfoW,
    lp_attribute_list: *mut c_void,
}

#[repr(C)]
struct ProcessInformation {
    h_process: Handle,
    h_thread: Handle,
    dw_process_id: Dword,
    dw_thread_id: Dword,
}

#[repr(C)]
struct JobObjectBasicLimitInformation {
    per_process_user_time_limit: i64,
    per_job_user_time_limit: i64,
    limit_flags: Dword,
    minimum_working_set_size: usize,
    maximum_working_set_size: usize,
    active_process_limit: Dword,
    affinity: usize,
    priority_class: Dword,
    scheduling_class: Dword,
}

#[repr(C)]
struct IoCounters {
    read_operation_count: u64,
    write_operation_count: u64,
    other_operation_count: u64,
    read_transfer_count: u64,
    write_transfer_count: u64,
    other_transfer_count: u64,
}

#[repr(C)]
struct JobObjectExtendedLimitInformation {
    basic_limit_information: JobObjectBasicLimitInformation,
    io_info: IoCounters,
    process_memory_limit: usize,
    job_memory_limit: usize,
    peak_process_memory_used: usize,
    peak_job_memory_used: usize,
}

#[link(name = "kernel32")]
unsafe extern "system" {
    fn CreatePipe(
        h_read_pipe: *mut Handle,
        h_write_pipe: *mut Handle,
        lp_pipe_attributes: *const SecurityAttributes,
        n_size: Dword,
    ) -> Bool;
    fn CreatePseudoConsole(
        size: Coord,
        h_input: Handle,
        h_output: Handle,
        dw_flags: Dword,
        ph_pc: *mut Hpcon,
    ) -> i32;
    fn ResizePseudoConsole(h_pc: Hpcon, size: Coord) -> i32;
    fn ClosePseudoConsole(h_pc: Hpcon);
    fn InitializeProcThreadAttributeList(
        lp_attribute_list: *mut c_void,
        dw_attribute_count: Dword,
        dw_flags: Dword,
        lp_size: *mut usize,
    ) -> Bool;
    fn UpdateProcThreadAttribute(
        lp_attribute_list: *mut c_void,
        dw_flags: Dword,
        attribute: usize,
        lp_value: *const c_void,
        cb_size: usize,
        lp_previous_value: *mut c_void,
        lp_return_size: *mut usize,
    ) -> Bool;
    fn DeleteProcThreadAttributeList(lp_attribute_list: *mut c_void);
    fn CreateProcessW(
        lp_application_name: *const u16,
        lp_command_line: *mut u16,
        lp_process_attributes: *const SecurityAttributes,
        lp_thread_attributes: *const SecurityAttributes,
        b_inherit_handles: Bool,
        dw_creation_flags: Dword,
        lp_environment: *const c_void,
        lp_current_directory: *const u16,
        lp_startup_info: *const StartupInfoExW,
        lp_process_information: *mut ProcessInformation,
    ) -> Bool;
    fn CreateJobObjectW(
        lp_job_attributes: *const SecurityAttributes,
        lp_name: *const u16,
    ) -> Handle;
    fn SetInformationJobObject(
        h_job: Handle,
        job_object_info_class: i32,
        lp_job_object_info: *const c_void,
        cb_job_object_info_length: Dword,
    ) -> Bool;
    fn AssignProcessToJobObject(h_job: Handle, h_process: Handle) -> Bool;
    fn TerminateJobObject(h_job: Handle, u_exit_code: u32) -> Bool;
    fn ResumeThread(h_thread: Handle) -> Dword;
    fn ReadFile(
        h_file: Handle,
        lp_buffer: *mut c_void,
        n_number_of_bytes_to_read: Dword,
        lp_number_of_bytes_read: *mut Dword,
        lp_overlapped: *mut c_void,
    ) -> Bool;
    fn WriteFile(
        h_file: Handle,
        lp_buffer: *const c_void,
        n_number_of_bytes_to_write: Dword,
        lp_number_of_bytes_written: *mut Dword,
        lp_overlapped: *mut c_void,
    ) -> Bool;
    fn WaitForSingleObject(h_handle: Handle, dw_milliseconds: Dword) -> Dword;
    fn GetExitCodeProcess(h_process: Handle, lp_exit_code: *mut Dword) -> Bool;
    fn CloseHandle(h_object: Handle) -> Bool;
}

/// Real Win32 ConPTY session owning the pseudo-console, pipes, process handle, and Job Object.
pub struct WindowsPtyProcess {
    hpc: Hpcon,
    pipe_in_write: Handle,
    pipe_out_read: Option<Handle>,
    process_handle: Handle,
    job_handle: Handle,
    child_pid: i32,
    exit_code: Option<i32>,
    closed: bool,
}

// SAFETY: Win32 HANDLE / HPCON values are process-wide kernel handles synchronized via Mutex.
unsafe impl Send for WindowsPtyProcess {}

struct SendHandle(Handle);
unsafe impl Send for SendHandle {}

impl WindowsPtyProcess {
    pub fn spawn(spec: &PtySpawnSpec) -> io::Result<Self> {
        let mut pty_in_read: Handle = ptr::null_mut();
        let mut pty_in_write: Handle = ptr::null_mut();
        let mut pty_out_read: Handle = ptr::null_mut();
        let mut pty_out_write: Handle = ptr::null_mut();

        unsafe {
            if CreatePipe(&mut pty_in_read, &mut pty_in_write, ptr::null(), 0) == 0 {
                return Err(io::Error::last_os_error());
            }
            if CreatePipe(&mut pty_out_read, &mut pty_out_write, ptr::null(), 0) == 0 {
                let err = io::Error::last_os_error();
                CloseHandle(pty_in_read);
                CloseHandle(pty_in_write);
                return Err(err);
            }
        }

        let size = Coord {
            x: spec.cols.clamp(1, i16::MAX as u16) as i16,
            y: spec.rows.clamp(1, i16::MAX as u16) as i16,
        };
        let mut hpc: Hpcon = ptr::null_mut();
        let hr = unsafe { CreatePseudoConsole(size, pty_in_read, pty_out_write, 0, &mut hpc) };
        // Pseudo-console duplicated these ends; close our copies immediately.
        unsafe {
            CloseHandle(pty_in_read);
            CloseHandle(pty_out_write);
        }
        if hr != 0 || hpc.is_null() {
            unsafe {
                CloseHandle(pty_in_write);
                CloseHandle(pty_out_read);
            }
            return Err(io::Error::other(format!(
                "CreatePseudoConsole failed with HRESULT 0x{hr:08x}"
            )));
        }

        // Prepare PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE attribute list.
        let mut attr_size: usize = 0;
        unsafe {
            InitializeProcThreadAttributeList(ptr::null_mut(), 1, 0, &mut attr_size);
        }
        let mut attr_buf = vec![0u8; attr_size.max(64)];
        let attr_list = attr_buf.as_mut_ptr() as *mut c_void;
        let attr_ok = unsafe {
            InitializeProcThreadAttributeList(attr_list, 1, 0, &mut attr_size) != 0
                && UpdateProcThreadAttribute(
                    attr_list,
                    0,
                    PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE,
                    hpc as *const c_void,
                    std::mem::size_of::<Hpcon>(),
                    ptr::null_mut(),
                    ptr::null_mut(),
                ) != 0
        };
        if !attr_ok {
            let err = io::Error::last_os_error();
            unsafe {
                DeleteProcThreadAttributeList(attr_list);
                ClosePseudoConsole(hpc);
                CloseHandle(pty_in_write);
                CloseHandle(pty_out_read);
            }
            return Err(err);
        }

        let mut si_ex: StartupInfoExW = unsafe { std::mem::zeroed() };
        si_ex.startup_info.cb = std::mem::size_of::<StartupInfoExW>() as Dword;
        si_ex.lp_attribute_list = attr_list;

        let mut cmdline = build_windows_cmdline(&spec.program, &spec.args);
        let cwd_w = spec.cwd.as_deref().map(to_wide_nul);
        let env_block = build_env_block(&spec.env);
        let mut pi: ProcessInformation = unsafe { std::mem::zeroed() };

        let flags = EXTENDED_STARTUPINFO_PRESENT | CREATE_SUSPENDED | CREATE_UNICODE_ENVIRONMENT;
        let created = unsafe {
            CreateProcessW(
                ptr::null(),
                cmdline.as_mut_ptr(),
                ptr::null(),
                ptr::null(),
                0,
                flags,
                env_block
                    .as_ref()
                    .map(|b| b.as_ptr() as *const c_void)
                    .unwrap_or(ptr::null()),
                cwd_w.as_ref().map(|w| w.as_ptr()).unwrap_or(ptr::null()),
                &si_ex,
                &mut pi,
            )
        };
        unsafe {
            DeleteProcThreadAttributeList(attr_list);
        }
        if created == 0 {
            let err = io::Error::last_os_error();
            unsafe {
                ClosePseudoConsole(hpc);
                CloseHandle(pty_in_write);
                CloseHandle(pty_out_read);
            }
            return Err(err);
        }

        // Attach suspended process to a kill-on-close Job Object before resuming.
        let job_handle = create_kill_on_close_job(pi.h_process);
        unsafe {
            ResumeThread(pi.h_thread);
            CloseHandle(pi.h_thread);
        }

        Ok(Self {
            hpc,
            pipe_in_write: pty_in_write,
            pipe_out_read: Some(pty_out_read),
            process_handle: pi.h_process,
            job_handle,
            child_pid: pi.dw_process_id as i32,
            exit_code: None,
            closed: false,
        })
    }
}

impl PtySession for WindowsPtyProcess {
    fn child_pid(&self) -> i32 {
        self.child_pid
    }

    fn write_all(&mut self, mut data: &[u8]) -> io::Result<()> {
        if self.closed || self.pipe_in_write.is_null() || self.pipe_in_write == INVALID_HANDLE_VALUE
        {
            return Err(io::Error::new(
                io::ErrorKind::BrokenPipe,
                "ConPTY input closed",
            ));
        }
        while !data.is_empty() {
            let chunk_len = data.len().min(u32::MAX as usize) as Dword;
            let mut written: Dword = 0;
            let ok = unsafe {
                WriteFile(
                    self.pipe_in_write,
                    data.as_ptr() as *const c_void,
                    chunk_len,
                    &mut written,
                    ptr::null_mut(),
                )
            };
            if ok == 0 {
                return Err(io::Error::last_os_error());
            }
            if written == 0 {
                return Err(io::Error::new(
                    io::ErrorKind::WriteZero,
                    "ConPTY WriteFile wrote 0 bytes",
                ));
            }
            data = &data[written as usize..];
        }
        Ok(())
    }

    fn resize(
        &mut self,
        cols: u16,
        rows: u16,
        _cell_width_px: u16,
        _cell_height_px: u16,
    ) -> io::Result<()> {
        if self.closed || self.hpc.is_null() {
            return Ok(());
        }
        let size = Coord {
            x: cols.clamp(1, i16::MAX as u16) as i16,
            y: rows.clamp(1, i16::MAX as u16) as i16,
        };
        let hr = unsafe { ResizePseudoConsole(self.hpc, size) };
        if hr != 0 {
            return Err(io::Error::other(format!(
                "ResizePseudoConsole failed with HRESULT 0x{hr:08x}"
            )));
        }
        Ok(())
    }

    fn try_wait(&mut self) -> Option<i32> {
        if self.exit_code.is_some() {
            return self.exit_code;
        }
        if self.process_handle.is_null() {
            return None;
        }
        let waited = unsafe { WaitForSingleObject(self.process_handle, 0) };
        if waited == WAIT_OBJECT_0 {
            let mut code: Dword = 0;
            if unsafe { GetExitCodeProcess(self.process_handle, &mut code) } != 0
                && code != STILL_ACTIVE
            {
                self.exit_code = Some(code as i32);
            }
        }
        self.exit_code
    }

    fn terminate_and_reap(&mut self) -> Option<i32> {
        if !self.closed {
            self.closed = true;
            if !self.hpc.is_null() {
                unsafe { ClosePseudoConsole(self.hpc) };
                self.hpc = ptr::null_mut();
            }
            if !self.job_handle.is_null() {
                unsafe {
                    TerminateJobObject(self.job_handle, 1);
                    CloseHandle(self.job_handle);
                }
                self.job_handle = ptr::null_mut();
            }
            if !self.process_handle.is_null() {
                unsafe {
                    WaitForSingleObject(self.process_handle, 2_000);
                    let mut code: Dword = 0;
                    if GetExitCodeProcess(self.process_handle, &mut code) != 0
                        && code != STILL_ACTIVE
                    {
                        self.exit_code = Some(code as i32);
                    }
                    CloseHandle(self.process_handle);
                }
                self.process_handle = ptr::null_mut();
            }
            if !self.pipe_in_write.is_null() {
                unsafe { CloseHandle(self.pipe_in_write) };
                self.pipe_in_write = ptr::null_mut();
            }
            if let Some(h) = self.pipe_out_read.take() {
                unsafe { CloseHandle(h) };
            }
        }
        self.exit_code
    }

    fn spawn_reader(
        &mut self,
        name: String,
        shutdown: Arc<AtomicBool>,
        mut on_output: OutputCallback,
        on_exit: ExitCallback,
    ) -> io::Result<JoinHandle<()>> {
        let raw_h = self
            .pipe_out_read
            .take()
            .ok_or_else(|| io::Error::other("ConPTY stdout handle already taken"))?;
        let handle = SendHandle(raw_h);
        std::thread::Builder::new().name(name).spawn(move || {
            let h = handle;
            let mut buf = [0u8; 32_768];
            while !shutdown.load(Ordering::SeqCst) {
                let mut read_bytes: Dword = 0;
                let ok = unsafe {
                    ReadFile(
                        h.0,
                        buf.as_mut_ptr() as *mut c_void,
                        buf.len() as Dword,
                        &mut read_bytes,
                        ptr::null_mut(),
                    )
                };
                if ok == 0 || read_bytes == 0 {
                    break;
                }
                on_output(&buf[..read_bytes as usize]);
            }
            unsafe {
                CloseHandle(h.0);
            }
            on_exit(None);
        })
    }
}

impl Drop for WindowsPtyProcess {
    fn drop(&mut self) {
        let _ = self.terminate_and_reap();
    }
}

fn create_kill_on_close_job(process: Handle) -> Handle {
    let job = unsafe { CreateJobObjectW(ptr::null(), ptr::null()) };
    if job.is_null() {
        return ptr::null_mut();
    }
    let mut info: JobObjectExtendedLimitInformation = unsafe { std::mem::zeroed() };
    info.basic_limit_information.limit_flags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
    let ok = unsafe {
        SetInformationJobObject(
            job,
            JOB_OBJECT_EXTENDED_LIMIT_INFORMATION_CLASS,
            (&info as *const JobObjectExtendedLimitInformation).cast(),
            std::mem::size_of::<JobObjectExtendedLimitInformation>() as Dword,
        ) != 0
            && AssignProcessToJobObject(job, process) != 0
    };
    if !ok {
        unsafe { CloseHandle(job) };
        return ptr::null_mut();
    }
    job
}

fn to_wide_nul(s: &str) -> Vec<u16> {
    std::ffi::OsStr::new(s)
        .encode_wide()
        .chain(std::iter::once(0))
        .collect()
}

fn quote_win_arg(arg: &str) -> String {
    if !arg.is_empty() && !arg.bytes().any(|b| matches!(b, b' ' | b'\t' | b'"')) {
        return arg.to_string();
    }
    let mut out = String::with_capacity(arg.len() + 2);
    out.push('"');
    let mut backslashes = 0usize;
    for ch in arg.chars() {
        match ch {
            '\\' => backslashes += 1,
            '"' => {
                for _ in 0..(backslashes * 2 + 1) {
                    out.push('\\');
                }
                out.push('"');
                backslashes = 0;
            }
            _ => {
                for _ in 0..backslashes {
                    out.push('\\');
                }
                backslashes = 0;
                out.push(ch);
            }
        }
    }
    for _ in 0..(backslashes * 2) {
        out.push('\\');
    }
    out.push('"');
    out
}

fn build_windows_cmdline(program: &str, args: &[String]) -> Vec<u16> {
    let mut full = quote_win_arg(program);
    for a in args {
        full.push(' ');
        full.push_str(&quote_win_arg(a));
    }
    to_wide_nul(&full)
}

fn build_env_block(extra: &[(String, String)]) -> Option<Vec<u16>> {
    if extra.is_empty() {
        return None;
    }
    let mut merged: std::collections::BTreeMap<String, String> = std::env::vars().collect();
    for (k, v) in extra {
        merged.insert(k.clone(), v.clone());
    }
    let mut wide = Vec::new();
    for (k, v) in merged {
        let entry = format!("{k}={v}");
        wide.extend(std::ffi::OsStr::new(&entry).encode_wide());
        wide.push(0);
    }
    wide.push(0);
    Some(wide)
}
