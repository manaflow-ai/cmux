#![cfg(windows)]

use core::ffi::c_void;
use std::path::Path;
use std::ptr;
use tokio::process::Command;

type Handle = *mut c_void;

const CREATE_NEW_PROCESS_GROUP: u32 = 0x0000_0200;
const PROCESS_SET_QUOTA: u32 = 0x0100;
const PROCESS_TERMINATE: u32 = 0x0001;
const JOB_OBJECT_EXTENDED_LIMIT_INFORMATION_CLASS: i32 = 9;
const JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE: u32 = 0x0000_2000;

#[repr(C)]
struct JobObjectBasicLimitInformation {
    per_process_user_time_limit: i64,
    per_job_user_time_limit: i64,
    limit_flags: u32,
    minimum_working_set_size: usize,
    maximum_working_set_size: usize,
    active_process_limit: u32,
    affinity: usize,
    priority_class: u32,
    scheduling_class: u32,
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
    fn CreateJobObjectW(lp_job_attributes: *const c_void, lp_name: *const u16) -> Handle;
    fn SetInformationJobObject(
        h_job: Handle,
        job_object_info_class: i32,
        lp_job_object_info: *const c_void,
        cb_job_object_info_length: u32,
    ) -> i32;
    fn OpenProcess(dw_desired_access: u32, b_inherit_handle: i32, dw_process_id: u32) -> Handle;
    fn AssignProcessToJobObject(h_job: Handle, h_process: Handle) -> i32;
    fn TerminateJobObject(h_job: Handle, u_exit_code: u32) -> i32;
    fn CloseHandle(h_object: Handle) -> i32;
}

/// Guard owning a Win32 kill-on-close Job Object attached to an agent child process.
pub(crate) struct WindowsJobGuard {
    job: Handle,
}

unsafe impl Send for WindowsJobGuard {}

impl WindowsJobGuard {
    pub(crate) fn attach(pid: u32) -> Option<Self> {
        let job = unsafe { CreateJobObjectW(ptr::null(), ptr::null()) };
        if job.is_null() {
            return None;
        }
        let mut info: JobObjectExtendedLimitInformation = unsafe { std::mem::zeroed() };
        info.basic_limit_information.limit_flags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
        let ok = unsafe {
            SetInformationJobObject(
                job,
                JOB_OBJECT_EXTENDED_LIMIT_INFORMATION_CLASS,
                (&info as *const JobObjectExtendedLimitInformation).cast(),
                std::mem::size_of::<JobObjectExtendedLimitInformation>() as u32,
            ) != 0
        };
        if !ok {
            unsafe { CloseHandle(job) };
            return None;
        }
        let proc = unsafe { OpenProcess(PROCESS_SET_QUOTA | PROCESS_TERMINATE, 0, pid) };
        if proc.is_null() {
            unsafe { CloseHandle(job) };
            return None;
        }
        let assigned = unsafe { AssignProcessToJobObject(job, proc) != 0 };
        unsafe { CloseHandle(proc) };
        if !assigned {
            unsafe { CloseHandle(job) };
            return None;
        }
        Some(Self { job })
    }

    pub(crate) fn terminate(&mut self) {
        if !self.job.is_null() {
            unsafe {
                TerminateJobObject(self.job, 1);
                CloseHandle(self.job);
            }
            self.job = ptr::null_mut();
        }
    }
}

impl Drop for WindowsJobGuard {
    fn drop(&mut self) {
        self.terminate();
    }
}

pub(crate) fn configure_process_group(cmd: &mut Command) {
    cmd.creation_flags(CREATE_NEW_PROCESS_GROUP);
}

pub(crate) fn restrict_file_0600(_path: &Path) {}

pub(crate) fn wrap_sandbox(
    program: String,
    args: Vec<String>,
    _cwd: &str,
    _enabled: bool,
) -> (String, Vec<String>) {
    (program, args)
}
