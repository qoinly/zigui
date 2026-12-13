// How many bytes of UTF-8 a one-line text field holds. The kit's TextField, each platform's
// native field and every buffer a field's text is read into take their size from here, so
// what a field shows, what the app keeps and what is saved are the same text.
pub const BYTES: usize = 4096;
