import 'dart:ffi';
import 'dart:io' show pid;

import 'package:ffi/ffi.dart';

final class _JobLimits extends Struct {
  @Int64()
  external int perProcessTime;
  @Int64()
  external int perJobTime;
  @Uint32()
  external int flags;
  @UintPtr()
  external int minimumWorkingSet;
  @UintPtr()
  external int maximumWorkingSet;
  @Uint32()
  external int activeProcesses;
  @UintPtr()
  external int affinity;
  @Uint32()
  external int priorityClass;
  @Uint32()
  external int schedulerClass;
}

final class _ExtendedJobLimits extends Struct {
  external _JobLimits basic;
  @Array(6)
  external Array<Uint64> ioCounters;
  @UintPtr()
  external int processMemory;
  @UintPtr()
  external int jobMemory;
  @UintPtr()
  external int peakProcessMemory;
  @UintPtr()
  external int peakJobMemory;
}

/// Windows terminates an attached child when the desktop process exits.
final class WindowsProcessJob {
  WindowsProcessJob._(this._handle);
  final int _handle;
  static final _kernel = DynamicLibrary.open('kernel32.dll');
  static final _create = _kernel
      .lookupFunction<
        IntPtr Function(Pointer<Void>, Pointer<Utf16>),
        int Function(Pointer<Void>, Pointer<Utf16>)
      >('CreateJobObjectW');
  static final _set = _kernel
      .lookupFunction<
        Int32 Function(IntPtr, Int32, Pointer<Void>, Uint32),
        int Function(int, int, Pointer<Void>, int)
      >('SetInformationJobObject');
  static final _open = _kernel
      .lookupFunction<
        IntPtr Function(Uint32, Int32, Uint32),
        int Function(int, int, int)
      >('OpenProcess');
  static final _assign = _kernel
      .lookupFunction<Int32 Function(IntPtr, IntPtr), int Function(int, int)>(
        'AssignProcessToJobObject',
      );
  static final _close = _kernel
      .lookupFunction<Int32 Function(IntPtr), int Function(int)>('CloseHandle');
  static final _enumProcesses = _kernel
      .lookupFunction<
        Int32 Function(Pointer<Uint32>, Uint32, Pointer<Uint32>),
        int Function(Pointer<Uint32>, int, Pointer<Uint32>)
      >('K32EnumProcesses');

  static WindowsProcessJob attach(int pid, {int? mediaCommitLimit}) {
    final job = _create(nullptr, nullptr);
    if (job == 0) throw StateError('Could not create native process job.');
    try {
      using((arena) {
        final limits = arena<_ExtendedJobLimits>();
        limits.ref.basic.flags = 0x2000; // JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
        if (mediaCommitLimit != null) {
          // One decoder process, below-normal priority and a memory commit cap.
          limits.ref.basic.flags |= 0x8 | 0x20 | 0x100;
          limits.ref.basic.activeProcesses = 1;
          limits.ref.basic.priorityClass = 0x4000;
          limits.ref.processMemory = mediaCommitLimit;
        }
        if (_set(job, 9, limits.cast(), sizeOf<_ExtendedJobLimits>()) == 0) {
          throw StateError('Could not configure native process job.');
        }
      });
      // PROCESS_SET_QUOTA | PROCESS_TERMINATE
      final process = _open(0x101, 0, pid);
      if (process == 0)
        throw StateError('Could not open native child process.');
      try {
        if (_assign(job, process) == 0) {
          throw StateError(
            'Could not attach the native child to the desktop job.',
          );
        }
      } finally {
        _close(process);
      }
      return WindowsProcessJob._(job);
    } catch (_) {
      _close(job);
      rethrow;
    }
  }

  /// Confirms absence from a complete process list. A reused PID is live.
  static bool processDefinitelyExited(int ownerPid) => using((arena) {
    if (ownerPid <= 0 || ownerPid > 0xffffffff) return false;
    const capacity = 16384;
    const bufferBytes = capacity * 4;
    final ids = arena<Uint32>(capacity);
    final used = arena<Uint32>();
    if (_enumProcesses(ids, bufferBytes, used) == 0 ||
        used.value <= 0 ||
        used.value >= bufferBytes)
      return false;
    final running = ids.asTypedList(used.value ~/ 4);
    return running.contains(pid) && !running.contains(ownerPid);
  });

  void close() => _close(_handle);
}
