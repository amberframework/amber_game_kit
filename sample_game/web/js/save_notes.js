// The three save notes the Build a game stories promise (drafting-room#39,
// kit#26), and when each shows in the page's save-note line:
//
// - SAVED_ON_THIS_DEVICE: a write of the host's world, after a change, was
//   stored on this device (FS-261204-9a05).
// - SAVE_NOT_KEPT: the device refused to store a write; play goes on, and the
//   next change tries again (FS-261204-9a05).
// - OPENED_FROM_A_SAVE_FILE: the world from an opened save file is hosted
//   (FS-261204-9a07). Opening a file reloads the page, so the page marks the
//   save in sessionStorage before the reload and takes the mark when it
//   hosts that save.
export const SAVED_ON_THIS_DEVICE = "Saved on this device";
export const SAVE_NOT_KEPT = "This device could not keep the save";
export const OPENED_FROM_A_SAVE_FILE = "Opened from a save file";

const LIST_OF_WRITE_NOTES = Object.freeze(["", SAVED_ON_THIS_DEVICE, SAVE_NOT_KEPT]);

// The save note after a device write, given the note showing now.
// isKept answers whether the device stored the write; isFirstWrite whether it
// was the first write of a new save writer, which writes the world it starts
// with rather than a change. A refusal always shows. A stored write after a
// change replaces an empty or save-state note (an opened file's note too, once
// the player changed the world) and leaves any other note, such as "Invite
// link copied", showing.
export function noteAfterDeviceWrite(currentNote, { isKept, isFirstWrite }) {
  if (!isKept) return SAVE_NOT_KEPT;
  if (isFirstWrite) return currentNote;
  if (LIST_OF_WRITE_NOTES.includes(currentNote) || currentNote === OPENED_FROM_A_SAVE_FILE) return SAVED_ON_THIS_DEVICE;
  return currentNote;
}

// Marks *saveId* as opened from a file, for the page the reload brings up.
// A storage that refuses (a private window) loses only the note.
export function markOpenedFromFile(storage, key, saveId) {
  try { storage.setItem(key, saveId); } catch { /* the note is not shown */ }
}

// True when *saveId* is the save marked as opened from a file. The mark is
// taken either way, so it shows once.
export function takeOpenedFromFileMark(storage, key, saveId) {
  try {
    const marked = storage.getItem(key);
    storage.removeItem(key);
    return Boolean(saveId) && marked === saveId;
  } catch {
    return false;
  }
}
