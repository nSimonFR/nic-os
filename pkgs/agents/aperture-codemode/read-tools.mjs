// Typed read-only tools for a client that asks before every `execute`. No caller code runs:
// each `run` calls fixed upstream reads with arguments from a strict schema.
// A new entry must only read, whatever its arguments: `readOnlyHint` rests on that.
import { z } from "zod";

// A CR or LF would end the IMAP command the value is quoted into.
const line = z.string().min(1).max(200).regex(/^[^\x00-\x1f\x7f]*$/, "no control characters");
const int = (min, max) => z.number().int().min(min).max(max);
const mail = { account_name: z.enum(["gmail", "proton"]), mailbox: line.default("INBOX") };
const when = z.iso.datetime({ offset: true }).optional();

/** The iCloud-imported list's id is opaque: found by its name, never taken from the caller. */
async function remindersId(invoke) {
  const { calendars } = await invoke("nextcloud_nc_calendar_list_calendars", {});
  const found = calendars.filter((c) => c.display_name === "Reminders");
  if (found.length !== 1) throw new Error(`expected one Reminders calendar, found ${found.length}`);
  return found[0].name;
}

const TODO_FIELDS = ["uid", "summary", "status", "due", "current_due", "dtstart", "priority", "categories", "description", "recurring"];

export const readTools = {
  read_mail_list: {
    description: "List or search email metadata (id, subject, sender, date) in Gmail or Proton. Marks nothing.",
    input: {
      ...mail,
      page: int(1, 10_000).optional(),
      page_size: int(1, 100).optional(),
      order: z.enum(["asc", "desc"]).optional(),
      since: when,
      before: when,
      seen: z.boolean().optional(),
      flagged: z.boolean().optional(),
      subject: line.optional(),
      from_address: line.optional(),
      to_address: line.optional(),
      text: line.optional(),
    },
    run: (input, invoke) => invoke("mail_list_emails_metadata", input),
  },
  read_mail_bodies: {
    description: "Read the text of emails by id from read_mail_list. They stay unread.",
    input: {
      ...mail,
      email_ids: z.array(z.string().regex(/^[1-9][0-9]{0,9}$/, "a numeric id")).min(1).max(10),
      body_offset: int(0, 10_000_000).optional(),
      max_body_length: int(1, 20_000).default(4000).describe("Per email"),
      include_headers: z.array(line).max(10).default([]).describe("Extra headers to return"),
    },
    async run(input, invoke) {
      // Upstream sets \Seen when asked to: not a caller's argument, and always sent as false.
      const result = await invoke("mail_get_emails_content", { ...input, mark_as_read: false });
      // A newsletter's tracking links (~35k characters) push the text past the reply cap.
      return { ...result, emails: result.emails.map(({ links: _, ...email }) => email) };
    },
  },
  read_nextcloud_todos: {
    description: "List open (NEEDS-ACTION) Nextcloud tasks. iCloud Reminders are in the `reminders` list.",
    input: { list: z.enum(["personal", "reminders"]), summary_contains: line.optional() },
    async run({ list, ...input }, invoke) {
      const calendar_name = list === "personal" ? list : await remindersId(invoke);
      const args = { ...input, calendar_name, status: "NEEDS-ACTION" };
      const result = await invoke("nextcloud_nc_calendar_list_todos", args);
      // Whole todos (hrefs, etags, recurrence bookkeeping) pass the reply cap at ~25 of them.
      return { ...result, todos: result.todos.map((t) => Object.fromEntries(TODO_FIELDS.map((f) => [f, t[f]]))) };
    },
  },
  read_nextcloud_events: {
    description: "List events of the personal Nextcloud calendar between two dates (YYYY-MM-DD).",
    input: {
      start_date: z.iso.date(),
      end_date: z.iso.date(),
      limit: int(1, 500).default(50),
      title_contains: line.optional(),
    },
    run: (input, invoke) =>
      invoke("nextcloud_nc_calendar_list_events", { ...input, calendar_name: "personal", search_all_calendars: false }),
  },
};
