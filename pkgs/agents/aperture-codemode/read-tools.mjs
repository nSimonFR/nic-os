// Typed read-only tools for a client that asks before every `execute`. No caller code runs:
// each tool dispatches fixed upstream reads with arguments built from a strict schema.
// A new entry must only read, whatever its arguments: `readOnlyHint` rests on that.
import { z } from "zod";

// A CR or LF would end the IMAP command the value is quoted into.
const line = z.string().max(200).regex(/^[^\x00-\x1f\x7f]*$/, "no control characters");
const account = z.enum(["gmail", "proton"]).describe("Mail account");
const mailbox = line.min(1).optional().describe("Mailbox (default INBOX)");
const when = z.iso.datetime({ offset: true }).optional();
const day = z.iso.date();

/** The iCloud-imported task list's id is opaque: found by its name, never taken from the caller. */
async function todoCalendar(list, invoke) {
  if (list === "personal") return "personal";
  const { calendars } = await invoke("nextcloud_nc_calendar_list_calendars", {});
  const found = calendars.filter((c) => c.display_name === "Reminders");
  if (found.length !== 1) throw new Error(`expected one Reminders calendar, found ${found.length}`);
  return found[0].name;
}

/** Tracking URLs run to ~35k characters on a newsletter and push the text past the reply cap. */
const withoutLinks = (result) =>
  result?.emails ? { ...result, emails: result.emails.map(({ links: _, ...email }) => email) } : result;

const TODO_FIELDS = ["uid", "summary", "status", "due", "current_due", "dtstart", "priority", "categories", "description", "recurring"];

/** Whole todos pass the reply cap at ~25 of them (hrefs, etags, recurrence bookkeeping). */
const slimTodos = (result) =>
  result?.todos
    ? {
        ...result,
        todos: result.todos.map((todo) =>
          Object.fromEntries(TODO_FIELDS.map((f) => [f, todo[f]]).filter(([, v]) => v != null && v !== "" && v !== false)),
        ),
      }
    : result;

export const readTools = [
  {
    name: "read_mail_list",
    upstream: "mail_list_emails_metadata",
    description: "List or search email metadata (id, subject, sender, date) in Gmail or Proton. Marks nothing.",
    input: {
      account_name: account,
      mailbox,
      page: z.number().int().min(1).optional(),
      page_size: z.number().int().min(1).max(100).optional(),
      order: z.enum(["asc", "desc"]).optional(),
      since: when,
      before: when,
      seen: z.boolean().optional(),
      flagged: z.boolean().optional(),
      answered: z.boolean().optional(),
      has_attachment: z.boolean().optional(),
      subject: line.optional(),
      from_address: line.optional(),
      to_address: line.optional(),
      body: line.optional(),
      text: line.optional(),
    },
  },
  {
    name: "read_mail_bodies",
    upstream: "mail_get_emails_content",
    description: "Read the text of emails by id from read_mail_list. They stay unread.",
    input: {
      account_name: account,
      mailbox,
      email_ids: z.array(z.string().regex(/^[1-9][0-9]{0,9}$/, "a numeric id")).min(1).max(10),
      body_offset: z.number().int().min(0).optional(),
      max_body_length: z.number().int().min(1).max(20_000).optional().describe("Per email (default 4000)"),
      include_headers: z.array(line.min(1)).max(10).optional().describe("Extra headers to return (default none)"),
    },
    // Upstream sets \Seen when asked to: not a caller's argument, and always sent as false.
    args: (input) => ({ max_body_length: 4000, include_headers: [], ...input, mark_as_read: false }),
    result: withoutLinks,
  },
  {
    name: "read_nextcloud_todos",
    upstream: "nextcloud_nc_calendar_list_todos",
    description: "List open (NEEDS-ACTION) Nextcloud tasks. iCloud Reminders are in the `reminders` list.",
    input: { list: z.enum(["personal", "reminders"]), summary_contains: line.optional() },
    args: async ({ list, ...input }, invoke) => ({
      ...input,
      calendar_name: await todoCalendar(list, invoke),
      status: "NEEDS-ACTION",
    }),
    result: slimTodos,
  },
  {
    name: "read_nextcloud_events",
    upstream: "nextcloud_nc_calendar_list_events",
    description: "List events of the personal Nextcloud calendar between two dates.",
    input: {
      start_date: day.describe("YYYY-MM-DD"),
      end_date: day.describe("YYYY-MM-DD"),
      limit: z.number().int().min(1).max(500).optional(),
      title_contains: line.optional(),
    },
    args: (input) => ({ limit: 50, ...input, calendar_name: "personal", search_all_calendars: false }),
  },
];
