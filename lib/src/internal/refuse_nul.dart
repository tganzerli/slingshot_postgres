/// Throws [ArgumentError] when [text] has a NUL character. It crosses to C as
/// a NUL-terminated string, so what follows the NUL would be dropped with no
/// error. The message names [what] but does not repeat the text, which may
/// hold a secret.
void refuseNul(String text, String what) {
  if (text.contains('\u0000')) {
    throw ArgumentError('$what cannot contain a NUL character');
  }
}
