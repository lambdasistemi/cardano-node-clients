{- |
Module      : Cardano.Node.Client.E2E.OwnedProcess
Description : A subprocess that cannot outlive the process that started it
License     : Apache-2.0

A child started here is the leader of a session of its own (so it and anything it starts form one process group that can be signalled whole)
and is made to die when its parent does. The parent cannot be relied on to run its own clean-up: it may be killed by @SIGKILL@, by the
out-of-memory killer or by a crash, and a child that merely waits to be terminated by it is then left running with the init process as its parent.

Two mechanisms, chosen by 'ParentDeath':

* 'ParentDeathSignal': the kernel signals the child the moment its parent dies, @prctl(PR_SET_PDEATHSIG)@ set between the fork and the exec.
  Linux only. The signal is tied to the parent /thread/ that created the child, not to the process, so the thread that forks is kept for the life of
  the child: with the threaded runtime it is an operating-system thread of its own (@forkOS@) that stays blocked until the child is stopped.
* 'ParentWatcher': a small guardian process, started next to the child, that notices its own parent change (the launcher died) and kills the
  child's group. The platform default wherever the kernel signal does not exist, macOS included. Its limit: the
  guardian is started after the child, so a launcher killed in the instants between the two leaves the child running.

A failure of the parent-death setup, like a failure to execute the command, is reported to the caller as an 'IOException' before the command runs.

Between the fork and the command the child runs no Haskell: all it does there is one C function, so the runtime starts no thread in it and no
handler of the launcher's runs in it. The command keeps the signals its launcher ignores or blocks, and gets descriptors 0, 1 and 2 only. A command
given by name is looked for in @PATH@ as the platform's @execvp@ looks.
-}
module Cardano.Node.Client.E2E.OwnedProcess (
    Ending (..),
    OwnedProcess,
    ParentDeath (..),
    defaultParentDeath,
    ownedPid,
    pollOwned,
    spawnOwned,
    spawnOwnedWith,
    stopOwned,
) where

import Cardano.Node.Client.E2E.OwnedProcess.Internal (
    Ending (..),
    OwnedProcess,
    ParentDeath (..),
    defaultParentDeath,
    ownedPid,
    pollOwned,
    spawnOwned,
    spawnOwnedWith,
    stopOwned,
 )
