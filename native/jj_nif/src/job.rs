//! Each job owns its input, its process monitor and its reply token. No BEAM
//! terms or scheduler stacks are retained by jj's async futures.
use std::collections::VecDeque;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{self, Receiver, SyncSender};
use std::thread;
use std::time::{Duration, Instant};

use anyhow::{Result, ensure};
use rustler::{Atom, Env, LocalPid, Monitor, NewBinary, OwnedEnv, Resource, ResourceArc};

use crate::protocol::{Failure, Options, Request, atoms};

pub struct Control {
    owner: LocalPid,
    stopped: AtomicBool,
    wake: SyncSender<()>,
}

impl Control {
    fn signal(&self, resume: bool) {
        if !resume {
            self.stopped.store(true, Ordering::Release);
        }
        let _ = self.wake.try_send(());
    }
}

#[rustler::resource_impl]
impl Resource for Control {
    fn down(&self, _env: Env, _pid: LocalPid, _monitor: Monitor) {
        self.signal(false);
    }
}

#[rustler::nif]
fn signal(control: ResourceArc<Control>, resume: bool) {
    control.signal(resume);
}

pub struct Job {
    pub options: Options,
    pub failure: Failure,
    control: ResourceArc<Control>,
    monitor: Monitor,
    resume: Receiver<()>,
    deadline: Instant,
}

#[derive(Debug)]
pub struct Reject(pub Atom);

impl std::fmt::Display for Reject {
    fn fmt(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
        write!(f, "{:?}", self.0)
    }
}

impl std::error::Error for Reject {}

impl Job {
    pub fn check(&self) -> Result<()> {
        ensure!(
            !self.control.stopped.load(Ordering::Acquire),
            Reject(atoms::cancelled())
        );
        ensure!(Instant::now() < self.deadline, Reject(atoms::timeout()));
        Ok(())
    }

    pub fn budget(&self) -> Budget {
        Budget(self.options.max_output)
    }

    // A stream has at most one outstanding chunk. Waiting blocks a native
    // worker, never a normal or dirty BEAM scheduler.
    pub fn chunk(&self, data: &[u8]) -> Result<()> {
        self.check()?;
        OwnedEnv::new()
            .send_and_clear(&self.control.owner, |env| {
                let mut bin = NewBinary::new(env, data.len());
                bin.as_mut_slice().copy_from_slice(data);
                (
                    self.control.clone(),
                    atoms::chunk(),
                    rustler::Binary::from(bin),
                )
            })
            .map_err(|_| Reject(atoms::cancelled()))?;
        let remaining = self.deadline.saturating_duration_since(Instant::now());
        let _ = self.resume.recv_timeout(remaining);
        self.check()
    }

    fn run(mut self, request: Request) {
        let result = catch_unwind(AssertUnwindSafe(|| {
            self.check()?;
            let output = pollster::block_on(crate::execute(&mut self, request))?;
            self.check()?;
            Ok(output)
        }))
        .unwrap_or_else(|_| {
            Err(anyhow::Error::new(Reject(atoms::transport_lost()))
                .context("native worker panicked"))
        });

        let result = result.map_err(|error: anyhow::Error| {
            if let Some(Reject(category)) = error.downcast_ref::<Reject>() {
                self.failure.category = *category;
            } else if error.chain().any(|e| {
                matches!(
                    e.downcast_ref::<jj_lib::backend::BackendError>(),
                    Some(jj_lib::backend::BackendError::InvalidUtf8 { .. })
                )
            }) {
                self.failure.category = atoms::unsupported_path_encoding();
            }
            let message = format!("{error:#}");
            let end = message.floor_char_boundary(self.options.max_diagnostics.min(message.len()));
            self.failure.diagnostics = message[..end].to_owned();
            self.failure
        });
        self.control.demonitor(None, &self.monitor);
        let _ = OwnedEnv::new().send_and_clear(&self.control.owner, |_| {
            (self.control.clone(), atoms::done(), result)
        });
    }
}

pub struct Budget(usize);

impl Budget {
    // The shared operations use the size of the equivalent CLI JSON line.
    // Count escaped bytes without materializing or transporting that line.
    pub fn record(&mut self, row: &impl serde::Serialize) -> Result<()> {
        struct Counter(usize);
        impl std::io::Write for Counter {
            fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> {
                self.0 += bytes.len();
                Ok(bytes.len())
            }
            fn flush(&mut self) -> std::io::Result<()> {
                Ok(())
            }
        }
        let mut count = Counter(1);
        serde_json::to_writer(&mut count, row)?;
        self.charge(count.0)
    }

    pub fn charge(&mut self, size: usize) -> Result<()> {
        self.0 = self
            .0
            .checked_sub(size)
            .ok_or(Reject(atoms::output_limit()))?;
        Ok(())
    }
}

// Bound both concurrent stacks and queued requests. Threads exit when the
// queue empties, so idle applications don't retain a private thread pool.
struct Queue {
    running: usize,
    pending: VecDeque<(Job, Request)>,
}

static QUEUE: Mutex<Queue> = Mutex::new(Queue {
    running: 0,
    pending: VecDeque::new(),
});

// Only the winner of the race with worker() owns the pending request. A
// successful withdrawal proves the job cannot have begun a transaction.
#[rustler::nif(schedule = "DirtyCpu")]
fn withdraw(env: Env, control: ResourceArc<Control>) -> bool {
    let task = {
        let mut queue = QUEUE.lock().unwrap_or_else(|e| e.into_inner());
        let index = queue
            .pending
            .iter()
            .position(|(job, _)| std::ptr::eq(&*job.control, &*control));
        index.and_then(|i| queue.pending.remove(i))
    };
    if let Some((job, _)) = task {
        control.demonitor(Some(env), &job.monitor);
        true
    } else {
        false
    }
}

fn worker() {
    loop {
        let task = {
            let mut queue = QUEUE.lock().unwrap_or_else(|e| e.into_inner());
            let Some(task) = queue.pending.pop_front() else {
                queue.running -= 1;
                return;
            };
            task
        };
        task.0.run(task.1);
    }
}

fn submit(job: Job, request: Request) -> Result<()> {
    let mut queue = QUEUE.lock().unwrap_or_else(|e| e.into_inner());
    ensure!(queue.pending.len() < 256, "native worker queue is full");
    if queue.running < 16 {
        thread::Builder::new()
            .name("jj".into())
            .stack_size(8 << 20)
            .spawn(worker)?;
        queue.running += 1;
    }
    queue.pending.push_back((job, request));
    Ok(())
}

// Decoding copies the full request, including potentially large ID lists.
// No repository I/O happens on the scheduler.
#[rustler::nif(schedule = "DirtyCpu")]
fn start(env: Env, options: Options, request: Request) -> Result<ResourceArc<Control>, Atom> {
    let owner = env.pid();
    let (wake, resume) = mpsc::sync_channel(1);
    let control = ResourceArc::new(Control {
        owner,
        stopped: AtomicBool::new(false),
        wake,
    });
    let monitor = control
        .monitor(Some(env), &owner)
        .ok_or_else(atoms::transport_lost)?;
    let deadline = Instant::now()
        .checked_add(Duration::from_millis(options.timeout))
        .ok_or_else(atoms::timeout)?;
    let failure = Failure {
        category: atoms::command_failed(),
        phase: atoms::execute(),
        outcome: atoms::unchanged(),
        operation_id: None,
        heads: Vec::new(),
        diagnostics: String::new(),
    };
    let job = Job {
        options,
        failure,
        control: control.clone(),
        monitor,
        resume,
        deadline,
    };
    submit(job, request).map_err(|_| atoms::transport_lost())?;
    Ok(control)
}
