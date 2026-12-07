const corsHeaders: Record<string, string> = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers":
    "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "GET, OPTIONS",
};

interface BookRow {
  id: string;
  title: string;
  author: string;
}

interface LoanRow {
  book_id: string;
}

interface PopularBook {
  title: string;
  author: string;
  borrow_count: number;
}

function jsonResponse(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: {
      ...corsHeaders,
      "Content-Type": "application/json; charset=utf-8",
    },
  });
}

function buildRestHeaders(key: string): Record<string, string> {
  const trimmed = key.trim();
  const headers: Record<string, string> = {
    apikey: trimmed,
    Accept: "application/json",
  };
  if (trimmed.split(".").length === 3) {
    headers.Authorization = `Bearer ${trimmed}`;
  }
  return headers;
}

Deno.serve(async (req: Request): Promise<Response> => {
  if (req.method === "OPTIONS") {
    return new Response("ok", { status: 200, headers: corsHeaders });
  }

  if (req.method !== "GET") {
    return jsonResponse({ error: "Method not allowed" }, 405);
  }

  const supabaseUrl = Deno.env.get("SUPABASE_URL")?.replace(/\/+$/, "");
  const serverKey =
    Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ||
    Deno.env.get("SUPABASE_ANON_KEY");

  if (!supabaseUrl || !serverKey) {
    return jsonResponse(
      { error: "Supabase environment variables are missing" },
      500,
    );
  }

  try {
    const restHeaders = buildRestHeaders(serverKey);

    const booksRes = await fetch(
      `${supabaseUrl}/rest/v1/books?select=id,title,author&order=title.asc`,
      { method: "GET", headers: restHeaders },
    );
    if (!booksRes.ok) {
      const detail = await booksRes.text();
      return jsonResponse(
        { error: `Failed to fetch books (${booksRes.status}): ${detail}` },
        500,
      );
    }
    const books = (await booksRes.json()) as BookRow[];

    const pageSize = 1000;
    const allLoans: LoanRow[] = [];
    let offset = 0;

    while (true) {
      const loansRes = await fetch(
        `${supabaseUrl}/rest/v1/loans?select=book_id&limit=${pageSize}&offset=${offset}`,
        { method: "GET", headers: restHeaders },
      );
      if (!loansRes.ok) {
        const detail = await loansRes.text();
        return jsonResponse(
          { error: `Failed to fetch loans (${loansRes.status}): ${detail}` },
          500,
        );
      }
      const loanPage = (await loansRes.json()) as LoanRow[];
      if (!Array.isArray(loanPage) || loanPage.length === 0) {
        break;
      }
      allLoans.push(...loanPage);
      if (loanPage.length < pageSize) {
        break;
      }
      offset += pageSize;
    }

    const borrowCounts = new Map<string, number>();
    for (const loan of allLoans) {
      borrowCounts.set(loan.book_id, (borrowCounts.get(loan.book_id) ?? 0) + 1);
    }

    const popular: PopularBook[] = (books ?? [])
      .map((book) => ({
        title: book.title,
        author: book.author,
        borrow_count: borrowCounts.get(book.id) ?? 0,
      }))
      .sort((a, b) => {
        if (b.borrow_count !== a.borrow_count) {
          return b.borrow_count - a.borrow_count;
        }
        return a.title.localeCompare(b.title);
      })
      .slice(0, 3);

    return jsonResponse(popular, 200);
  } catch (err) {
    const message = err instanceof Error ? err.message : "Unexpected server error";
    return jsonResponse({ error: message }, 500);
  }
});