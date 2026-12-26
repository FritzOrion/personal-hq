# Atrium's encryption format

How Atrium seals each synced value on the device before it goes to the sync service ([ADR 0017](../decisions/0017-encrypting-synced-data.md)), how it dates and signs each edit ([ADR 0024](../decisions/0024-sync-through-cloudflare-d1.md)), how the recovery code locks a copy of its keys ([ADR 0018](../decisions/0018-encryption-keys-and-recovery-code.md)), and how a backup file holds all of it.

The format is public on purpose. Its security rests on the key alone, so anyone with the key and this page could read their data without Atrium.

- **Versions:** `hq1` for sealed values, `as1` for signatures, `hqr1` for the locked copy of the keys, and `ab1` for backups. Edit times have no version.
- **Code:** `Packages/AtriumKit/Sources/Sealing`, and `Backup.swift` in `Packages/AtriumKit/Sources/Persistence`
- **Checked by:** `SealingTests`, against the [test vectors](#test-vectors). An independent implementation written from this page produced them: [`scripts/sealing-reference.py`](../../scripts/sealing-reference.py), in Python with pyca/cryptography.
- **Frozen:** data already sealed, edits already dated and signed, and codes on paper depend on this page. A change needs a new version, such as `hq2` or `as2`.
- **Not frozen yet:** [backups](#backups). No real backup exists, so `ab1` can still change. It's frozen from the moment the first one is made, in step S9 of the sync plan ([CLAUDE.md](../../CLAUDE.md), "Status").

## Keys
- **The content key** is 32 random bytes from the system's secure random generator.
- **The key ID** is the first 4 bytes of HKDF-SHA256 of the content key, with the info `HQ key ID v1`, written as 8 lowercase hex digits.
  - Every sealed value records it, so a device can tell which key opens the value.
  - It reveals nothing useful about the key.
- **The value key** is 32 bytes of HKDF-SHA256 of the content key, with the info `HQ sealed values v1`.
  - Values are sealed with this key, never with the content key itself.
  - That way, other uses of the content key added later get keys of their own.
- **The signing key** is 32 bytes of HKDF-SHA256 of the content key, with the info `Atrium sync signature v1`. It makes and checks [signatures](#signatures).
- A [backup](#backups) has a key of its own, also made from the content key.
- The key ID, the value key and the signing key use no salt (zero length). [RFC 5869](https://www.rfc-editor.org/rfc/rfc5869) treats that as 32 zero bytes, and the content key is already random.

## Plaintext
A value keeps its SQLite storage class. Its first byte, the tag, says which class it is:

| Tag | Value | What follows the tag |
|---|---|---|
| `0x00` | NULL | the marker and padding |
| `0x01` | integer | 8 bytes: the signed 64-bit integer, big-endian |
| `0x02` | real | 8 bytes: the bits of the IEEE 754 double, big-endian |
| `0x03` | text | its UTF-8 bytes, then the marker and padding |
| `0x04` | blob | its bytes, then the marker and padding |

- **Numbers** are always 9 bytes, so they aren't padded.
- **NULL, text and blobs are padded.** They end with the marker byte `0x80`, then `0x00` bytes up to the padded length *P(n)*. Here *n* counts the tag, the bytes and the marker.
  - *P(n)* = 64 when *n* ≤ 64.
  - Above 64, *P(n)* uses "Padmé" padding (Nikitin et al., 2019).
    - Let *E* = ⌊log₂ *n*⌋ and *S* = ⌊log₂ *E*⌋ + 1.
    - *P(n)* is *n* rounded up to a multiple of 2^(*E* − *S*).
  - For example, 5 → 64, 65 → 72, 100 → 104, 300 → 304, 1,200 → 1,216 and 5,000 → 5,120.
  - So short values all look alike, and a longer one shows its size only to within about 3–12%.
  - Padding NULL as well hides whether a text field is empty.
- **The longest plaintext** is 524,288 bytes (512 KiB), padding included. The sync service's database, Cloudflare D1, holds at most 2 MB in one row, so larger values will go to file storage instead.
- **A reader rejects anything else:**
  - an unknown tag
  - a number that isn't 9 bytes long
  - a missing marker, or a nonzero byte after it
  - a length other than *P(n)*
  - a NULL with bytes before the marker
  - text that isn't valid UTF-8

## Encryption
- **The cipher** is AES-256-GCM with the value key, a random 12-byte nonce and a 16-byte tag.
- **The additional authenticated data** binds the value to its field and key. It's these five parts, joined by single zero bytes (`0x00`):
  1. the format version, `hq1`
  2. the key ID
  3. the table: the sealed table's name, which the sync service sees too (for example `sealedNotes`)
  4. the column: the column's name, which the sync service sees too
  5. the row ID: the row's UUID, in lowercase with hyphens
- **Table and column names** contain only ASCII letters, digits and underscores, and don't start with a digit. So they can't contain the zero byte, and no two fields share additional data.

## The sealed value
The sealed table stores, and the sync service receives, this text:

```
hq1.<key ID>.<base64 of the nonce, the ciphertext and the tag>
```

- Base64 is the standard alphabet ([RFC 4648, section 4](https://www.rfc-editor.org/rfc/rfc4648#section-4)), with `=` padding and no line breaks.
- A reader accepts only the exact text a writer makes. Another spelling of the same bytes is rejected.

## Opening a value
1. **Read the text.** If its first part names another version, such as `hq2`, a newer Atrium sealed it.
2. **Find the key.** If no key on the device has the value's key ID, the value waits until the key arrives.
3. **Open the box** with the field's additional data.
   - If more than one key has that ID, try each. It happens only by chance, about once in 4 billion pairs of keys.
   - If none opens it, the value was changed, damaged or copied from another field, and it's set aside.
4. **Read the plaintext.**

## The recovery code
The recovery code unlocks a copy of the content keys that syncs with the owner's data. A device that can't get the keys from iCloud Keychain gets them back with it.

- **The characters** are the 32 of Crockford's Base32: `0123456789ABCDEFGHJKMNPQRSTVWXYZ`. Each stands for its position, 0 to 31. There's no I, L, O or U, so nothing looks like 1 or 0.
- **A code** is 28 characters:
  - The first 26 are random. Each is drawn uniformly from the 32 with the system's secure random generator, so a code holds 130 random bits.
  - The last 2 are check characters.
- **Atrium writes it** in 7 groups of 4, joined by hyphens, such as `0123-4567-89AB-CDEF-GHJK-MNPQ-RSWX`.

### Check characters
They catch a mistyped code before Atrium tries it.
- **The arithmetic** is in GF(32), the field of polynomials over GF(2) modulo x⁵ + x² + 1 (`0x25`):
  - Adding is XOR.
  - α is the polynomial x, the value 2. It generates every nonzero value.
- **For a code's values** c₀ to c₂₇, both of these sums are 0:
  - c₀ + c₁ + … + c₂₇
  - c₀ + α·c₁ + α²·c₂ + … + α²⁷·c₂₇
- **So the check characters are:**
  - c₂₆ = (B + α²⁷·A) / (α²⁶ + α²⁷)
  - c₂₇ = A + c₂₆
  - Here A = c₀ + c₁ + … + c₂₅, and B = c₀ + α·c₁ + … + α²⁵·c₂₅.
- **What they catch:**
  - always: one wrong character, two swapped characters, and any other mistake in at most two places
  - all but about 1 in 1,024 larger mistakes

### Reading a typed code
1. Go through the text one Unicode code point at a time. Skip every one that isn't an ASCII letter or digit, such as spaces, line breaks, hyphens, dashes and accents.
2. Read letters in either case. Read O as 0, and I and L as 1. U isn't valid.
3. There must be exactly 28 characters, and both sums must be 0.

### The recovery key
- **The recovery key** is 32 bytes of HKDF-SHA256 of the code.
  - The input is the code's 28 characters in capitals, without hyphens, in ASCII.
  - There's no salt, and the info is `HQ recovery code v1`.
- **No slow password hash is needed.** The code is random, so slowing down each guess would add nothing.

## The locked copy of the keys
Atrium keeps one locked copy of the content keys, which syncs as this text:

```
hqr1.<key IDs>.<base64 of the nonce, the ciphertext and the tag>
```

- **The key IDs** belong to the keys inside, in order, joined by `+`. The first is the key that seals new values. The others only open older ones.
- **The plaintext** is each key's 32 bytes, in the same order. A copy holds 1 to 16 keys.
- **The cipher** is AES-256-GCM with the recovery key, a random 12-byte nonce and a 16-byte tag.
- **The additional authenticated data** is the text before the last `.`, in ASCII: `hqr1.` and the key IDs.
- **Base64** is written as for sealed values, and a reader accepts only the exact text a writer makes.
- **A reader rejects** a copy that doesn't open, and a copy whose keys don't have the IDs it lists, in order.
- **One code locks one copy.** A new code locks a new copy, which replaces the old one on the sync service and on every device, so the old code no longer opens it.

## Edit times
Every edit and every erase has a time, and the latest edit to a field wins. A time is this text:

```
<milliseconds>-<counter>-<random digits>
```

- **The milliseconds** are 13 digits: the milliseconds since the start of 1970 in UTC, with zeros in front if needed.
- **The counter** is 6 digits, with zeros in front.
- **The random digits** are 16 lowercase hex digits. A device draws them with the system's secure random generator each time it opens its database, and uses the same ones until it closes it. So two devices never write the same time, even after one was restored from the other's backup.
- **Times sort as text.** Every part has a fixed width, and in ASCII the digits come before the letters. So comparing two times byte by byte compares their milliseconds, then their counters, then their random digits.
- **A reader accepts only this exact text,** 37 characters long.

### Making a time
A new time depends only on the device's clock, its random digits, and the time of what the change replaces, if anything:
- An edit replaces the field's last edit, or the erase it undoes.
- An erase replaces the latest of the edits it lists.

The steps:
1. **Read the clock** in whole milliseconds since 1970. A clock before 1970 counts as 0, and one past 13 digits as 9999999999999.
2. **If nothing is replaced, or the clock is past the milliseconds of what is,** use the clock's milliseconds and the counter `000000`.
3. **Otherwise,** use the milliseconds of what is replaced, and its counter plus one. After `999999` comes the next millisecond, with the counter `000000`.
4. **Nothing comes after `9999999999999-999999`.** A change that replaces a time with those parts can't have one, so the app refuses it.

So a change is always later than what it replaces, even if the clock was set back or another device's clock is ahead. A clock that was wrong and is put right affects only the fields that were edited meanwhile.

## Signatures
Each edit and erase is signed with a key that only the owner's devices have. A signature is this text:

```
as1.<key ID>.<base64 of the code>
```

- **The code** is 32 bytes: HMAC-SHA256 with the signing key.
- **It covers these six parts,** in UTF-8, joined by single zero bytes (`0x00`):
  1. the key ID of the content key that the signing key comes from
  2. the table: the sealed table's name
  3. the row ID: the row's UUID, in lowercase with hyphens
  4. the column: the column's name, or nothing for an erase
  5. the edit time
  6. the value: the letter `v` and then the value, or only the letter `n` for NULL
- **An edit's value** is exactly what the sync service gets: a sealed value, another item's ID, or NULL.
- **An erase's value** is the exact text that lists what its author had seen, which the service calls `seen`. It's a JSON object from each column to its edit time, or to `""` for a value the device couldn't show.
- **No two changes give the same bytes.** The first five parts can't contain the zero byte, so the value begins after the fifth one, whatever it holds. No column's name is empty, so an edit never looks like an erase.
- **Base64** is written as for sealed values, and a reader accepts only the exact text a writer makes.

### Checking a signature
1. **Read the text.** If its first part names another version, such as `as2`, a newer Atrium made it.
2. **Find the key** with the signature's key ID.
3. **Make the code again** with that key, and compare the two in constant time. If more than one key has that ID, try each.

There are three answers:
- **Signed by the owner:** one of the keys gives the same code.
- **Can't tell yet:** no key on the device has that ID, or a newer Atrium made the signature. The key or an update may still arrive, so the change waits.
- **Not signed by the owner:** anything else, including text that isn't a signature.

## Backups
A backup is one file. With it and the recovery code, a new device gets everything back, even if every other device and the sync service's data are gone.

**It holds what syncs, and nothing else:** every sealed table, the record of each field's last edit, and the list of erased items. A device restored from it is one that was offline since the backup was made. The readable tables aren't in it, nor is anything Atrium keeps on one device only.

The file is a text header, then a sealed body.

### The header
Three lines of ASCII, each ending in a line feed (`0x0A`):

```
ab1.<key ID>.<base64 of the salt>
<the locked copy of the keys, or nothing>
<when its code was made, or nothing>
```

- **The key ID** names the content key that the body key comes from.
- **The salt** is 32 random bytes, new for each backup. Base64 is written as for sealed values.
- **The locked copy** is the [text that syncs](#the-locked-copy-of-the-keys), as it is. It's here because someone with only the file and the recovery code needs it to get the key.
  - It's 1 to 4,000 characters from `!` to `~` (`0x21` to `0x7E`), so it's one line.
  - It may be a later version than `hqr1`. A reader needs to understand it only to unlock it.
- **When its code was made** is in milliseconds since the start of 1970 in UTC: 1 to 13 digits, with no zeros in front, or `0`.
- **The last two lines** are both there or both empty. They're empty when there's no recovery code yet. Only a device that has the key can open such a backup.
- **The header is at most 4,096 bytes.** A reader that hasn't found the third line feed by then gives up.
- A reader accepts only the exact text a writer makes.

**Which key it names:** the first key of the locked copy that the writing device has. If there's none, it's the key that seals new values. The two usually match, but an older key can reach a device after its code was made. Until there's a new code, that key seals new values and the code doesn't unlock it. The code still opens the file, and those values wait until the key arrives.

### The body
- **The body key** is 32 bytes of HKDF-SHA256 of the content key, with the header's salt as the salt and the info `Atrium backup v1`.
- **The plaintext is cut into chunks** of 1,048,576 bytes (1 MiB). The last chunk may be shorter, but it's never empty.
- **Each chunk is sealed** with AES-256-GCM and the body key, and written as its ciphertext, then its 16-byte tag. Nothing comes between chunks.
- **A chunk's nonce** is 12 bytes: the chunk's number as 11 bytes, big-endian, counting from 0, then one byte that is `0x01` for the last chunk and `0x00` for every other.
- **The additional authenticated data** of every chunk is the whole header, with its three line feeds.

This is the STREAM construction (Hoang, Reyhanitabar, Rogaway and Vizár, 2015), as the [age file format](https://github.com/C2SP/C2SP/blob/main/age.md) uses it. A chunk opens only in its own place, and the last one only as the last. So a file doesn't open if it was cut off, if anything follows its last chunk, or if any byte of it changed, the header's included.

### Inside the body
The plaintext is one raw DEFLATE stream ([RFC 1951](https://www.rfc-editor.org/rfc/rfc1951)) with no zlib or gzip wrapper. It holds JSON Lines: UTF-8 text in which each line is a JSON value and ends in a line feed.

- **A table starts with an object,** which names it and its columns: `{"table":"sealedTasks","columns":["id","listID","title"]}`
- **Each of its rows follows as an array,** with a value for each of those columns, in that order. A value is `null`, a string, or a 64-bit signed integer. The largest integers don't fit in a double, so a reader must not go through one.
- **A table with no rows** is only its object.

The tables come in this order, and a reader saves them in it:

1. **`erasedRows`:** the items erased for good. It comes first because an item whose list was erased opens with no list, but one whose list is only missing waits for it.
2. **Each sealed table,** after the tables its items refer to. A sealed value is its `hq1` text, a reference to another item is that item's ID, and `id` is the item's own.
3. **`versions`:** the last edit of each field.

| Table | Column | What it holds |
|---|---|---|
| `erasedRows` | `tableName`, `id` | the sealed table and the item |
| | `time` | the erase's [edit time](#edit-times), or `""` if this device never learned it |
| | `seen` | what its author had seen, as in [Signatures](#signatures) |
| | `state` | 0 if the sync service has the erase, 1 if it hasn't been sent |
| `versions` | `tableName`, `id`, `columnName` | the field |
| | `time` | the time of its last edit |
| | `base` | the time of what an unsent edit replaced on screen, or `""` |
| | `state` | 0 if the sync service has the edit, 1 if it hasn't been sent |

### Opening a backup
1. **Read the header.** If the file starts with another version, such as `ab2.`, a newer Atrium made it. If it doesn't start with `ab1.`, it isn't a backup.
2. **Find the key** with the header's key ID. If the device doesn't have it, the recovery code gets it from the header's locked copy. If more than one key has that ID, try each.
3. **Open the chunks in order.** The one that the file ends with is the last. If any doesn't open, the backup is damaged or cut off, and nothing from it is kept.
4. **Decompress them and read the lines.**
   - A table or column the reader doesn't know means a newer Atrium made the backup. The reader refuses it, because leaving something out would lose it silently.
   - A table or column that the reader knows and the backup lacks is normal: an older Atrium made it. The column takes its default.

Atrium restores only into an Atrium with nothing in it, and all at once or not at all.

## What this protects, and what it doesn't
- **Protected:** what every sealed value contains.
  - Nobody without the key can read it or change it unnoticed.
  - A value copied into another field, item or table doesn't open.
- **Protected:** what the signatures cover. Nobody without the key can make an edit or an erase, or change one unnoticed: its value, its time, or the field or item it belongs to.
- **Protected:** the locked copy of the keys. The recovery code holds 130 random bits, so nobody can guess it, even with the locked copy in hand.
- **Protected:** everything in a backup's body, the names of tables and the IDs of items included. Nobody without the key can read it, change it or cut it short unnoticed.
- **Visible in a backup without the key:** its header and its size. The header shows the key's ID, the locked copy with the IDs of the keys inside, and when the recovery code was made. The size shows roughly how much there is.
- **Visible to the sync service:** metadata ([ADR 0024, "What the service can and can't do"](../decisions/0024-sync-through-cloudflare-d1.md#decision)). That includes each value's rough size, and so whether a number field is empty. The locked copy shows the IDs of the keys inside, which reveal nothing about the keys.
- **Not prevented:**
  - Someone who can write to the sync service's database could put back an older value of the same field, with the time and signature it had. It still opens, and its signature is still good. A device that has a later edit can tell. A new device can't.
  - They could also hide an edit or an erase, or pass it on late. A signature proves what the owner wrote, not that nothing is missing.
  - A signature doesn't say which device made it. Anyone with the content key can make one.
  - They could delete or replace the locked copy, so the owner's code no longer opens it. They still can't read the keys, and Atrium shows it when the owner next checks the code.
  - Whoever has a recovery code and a saved copy of what it locked can read the keys inside. A new code doesn't change the keys, so it doesn't undo that. Only a new content key would ([ADR 0018](../decisions/0018-encryption-keys-and-recovery-code.md)).
  - Every backup is such a saved copy. One made before a new code still opens with the old code.
  - Whoever stores the backups could pass off an older one as the latest. It still opens, and gives back what it held. The newest edit time inside shows about how old it is.
- **Nonces:** random 12-byte nonces stay safe for about 4 billion (2³²) values per key ([NIST SP 800-38D](https://csrc.nist.gov/pubs/sp/800/38/d/final), section 8.3). Atrium seals a value each time a field is saved, so it would need over 100,000 saves a day for a century to get there. A new key starts the count again.
- **A backup's nonces** count up from 0 in every file. That's safe because each file's random salt gives it a key of its own.

## Test vectors
They use:
- **Content key:** the 32 bytes `00 01 02 … 1f`, whose key ID is `9170e41f`
- **Nonce:** the 12 bytes `a0 a1 a2 … ab`

The vectors reuse one nonce only so they can be repeated. Atrium never reuses a nonce.

### Sealed values
For table `sealedNotes`, column `title` and row `6f9619ff-8b86-d011-b42d-00c04fc964ff`:

| Value | Sealed value |
|---|---|
| The text `Hello, HQ` | `hq1.9170e41f.oKGio6SlpqeoqaqrHr7tqHW5BIzdsdSuEifo7XzB2gSO7/UnDttz7ba8Du7CSaEUIwxv9iyPtINScLrQWHFeYzMEjmGMXOPFHsNHDxflUov7NN5sswn1SXVuDmk=` |
| The integer 42 | `hq1.9170e41f.oKGio6SlpqeoqaqrHPaIxBnWKKy/GBMnXRoqbrApOE6AOk4P4g==` |
| NULL | `hq1.9170e41f.oKGio6SlpqeoqaqrHXaIxBnWKKyV4FSuEifo7XzB2gSO7/UnDttz7ba8Du7CSaEUIwxv9iyPtINScLrQWHFeYzMEjmGMXOPFHsNHD/mnLua7HtmI9J5VdatWV8A=` |

`SealingTests` also checks longer and padded values, and every kind of value that must be rejected.

### Edit times
With the random digits `0123456789abcdef`:

| Clock, in milliseconds | Replaces | Edit time |
|---|---|---|
| `1798156800123` | nothing | `1798156800123-000000-0123456789abcdef` |
| `1798156800123` | `1798156800122-000005-ffffffffffffffff` | `1798156800123-000000-0123456789abcdef` |
| `1798156800123` | `1798156800123-000000-ffffffffffffffff` | `1798156800123-000001-0123456789abcdef` |
| `1798156800123` | `1798160400000-000041-ffffffffffffffff` | `1798160400000-000042-0123456789abcdef` |
| `1798156800123` | `1798160400000-999999-ffffffffffffffff` | `1798160400001-000000-0123456789abcdef` |
| `1798156800123` | `9999999999999-999998-ffffffffffffffff` | `9999999999999-999999-0123456789abcdef` |
| `1798156800123` | `9999999999999-999999-0000000000000000` | none |
| `-1` | nothing | `0000000000000-000000-0123456789abcdef` |
| `10000000000000` | nothing | `9999999999999-000000-0123456789abcdef` |

The first clock reads 00:00:00.123 UTC on 25 December 2026. `SealingTests` also checks clocks with no date that fits, the order of thousands of times, and texts that must be rejected.

### Signatures
For the same table, row and content key as the sealed values, at `1798156800123-000000-0123456789abcdef`:

| Column | Value | Signature |
|---|---|---|
| `title` | the sealed text `Hello, HQ` above | `as1.9170e41f.eiXiMUWbMITHbKLlA4WR/etoZiL2VX6CNxCTZ5jSeRs=` |
| `title` | NULL | `as1.9170e41f.S7MHVb7dNgREqIfaxIeJPFLuyLS4/qnOrMiCd+xpBpA=` |
| `title` | the text `"Café ☕" n'est pas {"sealed"}` | `as1.9170e41f.Vw9gVBNjzKMN3eejdZk+Vo7bpK0f8dPslDtGCBULMho=` |
| `folderID` | the item's ID `0f8fad5b-d9cb-469f-a165-70867728950e` | `as1.9170e41f.aEuAmhknk6AHYNQeWGI28YxOI902Y3DCjyw/TF8pegE=` |
| none, an erase | `{"title":"1798156800122-000005-ffffffffffffffff","body":""}` | `as1.9170e41f.WPcL2IHKYeqnXl1QiDGkzxqx1cFjbS2AKdqJSjXHUbk=` |

`SealingTests` also checks empty text, a change to each part, keys that share an ID, and signatures that must be rejected.

### Recovery codes
| Random values c₀ to c₂₅ | Code |
|---|---|
| 0, 1, 2, …, 25 | `0123-4567-89AB-CDEF-GHJK-MNPQ-RSWX` |
| 26 zeros | `0000-0000-0000-0000-0000-0000-0000` |
| 26 values of 31 | `ZZZZ-ZZZZ-ZZZZ-ZZZZ-ZZZZ-ZZZZ-ZZEE` |
| 5, 6, 7, …, 30 | `5678-9ABC-DEFG-HJKM-NPQR-STVW-XYMF` |

The first code's recovery key is `f9229100628cea9e1440d20aea3462af7d9acf173a381649383d02cdffd47550`.

Reading typed codes:

| Typed | Read as |
|---|---|
| `0123 4567 89ab cdef ghjk mnpq rswx` | the first code |
| `Ol23-4567-89AB-CDEF-GHJK-MNPQ-RSWX` | the first code |
| `0122456789ABCDEFGHJKMNPQRSWX` | a typo (one wrong character) |
| `0123465789ABCDEFGHJKMNPQRSWX` | a typo (two characters swapped) |
| `0123456789UBCDEFGHJKMNPQRSWX` | not valid (U) |
| `0123456789ABCDEFGHJKMNPQRSW` | the wrong length |

`SealingTests` also checks line breaks, dashes, lowercase o, i and l, an empty code, and characters outside ASCII.

### The locked copy
Locking with the first code above and the nonce:
- **The content key alone** gives `hqr1.9170e41f.oKGio6Slpqeoqaqr5Cz4CiFvYeNG7muwx1zdcgirPXMoqxqaE4c3UdRia+n17b/vMMHYKlnhlTCtO53H`
- **It and a second key,** the 32 bytes `20 21 22 … 3f` with key ID `ad2b5c52`, give `hqr1.9170e41f+ad2b5c52.oKGio6Slpqeoqaqr5Cz4CiFvYeNG7muwx1zdcgirPXMoqxqaE4c3UdRia+kLPBdwEBfxP3pW+nu+vpBb3y/Q3GgqpyvcJuFp1q1O2IOek+yVgaEQuyqBZu3LIsE=`

### Backups
With the content key above, the salt `c0 c1 c2 … df`, the first locked copy above, and a code made at `1798156800123`:

- **The header** is these three lines, 167 bytes with their line feeds:

  ```
  ab1.9170e41f.wMHCw8TFxsfIycrLzM3Oz9DR0tPU1dbX2Nna29zd3t8=
  hqr1.9170e41f.oKGio6Slpqeoqaqr5Cz4CiFvYeNG7muwx1zdcgirPXMoqxqaE4c3UdRia+n17b/vMMHYKlnhlTCtO53H
  1798156800123
  ```

- **The body key** is `5e7c6c22f5bc148cb282e9c37159a31d40642f29986a6c7bd2c73e14723fc7c9`.
- **Sealing chunks.** The bytes `00 01 02 … ff`, repeated 4,096 times, fill one chunk exactly.

  | Plaintext | Body |
  |---|---|
  | the text `Hello, Atrium` | `lSl0Fl1TyjCVMHF0AxJdeUH5skppUVo9xP4QPmk=` in base64 |
  | those 1,048,576 bytes | 1,048,592 bytes, with the SHA-256 `875c0e1c67d06730dfdd159972002d6764bf2c8c71b93abb0f96c0ff46cb39f0` |
  | those and a zero byte | 1,048,609 bytes, with the SHA-256 `23b34f9a18e253c0f7dfcb6088c2df527fc4c0e4dd74721fc7801dec8120d179` |

`SealingTests` also checks headers that must be rejected and a body with any part changed. `BackupTests` restores a whole backup that the script made, and `make restore-drill` makes one that the script can open:

```
python -I scripts/sealing-reference.py open-backup build/restore-drill/Atrium.backup
```

DEFLATE allows many streams for the same text, so two writers' files can differ and both be right.
