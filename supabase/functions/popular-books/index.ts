import { createClient } from "npm:@supabase/supabase-js@2";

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

const corsHeaders: Record<string, string> = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "GET, OPTIONS",
};

function jsonResponse(body: unknown, status: number): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: {
      ...corsHeaders,
      "Content-Type": "application/json; charset=utf-8",
    },
  });
}

Deno.serve(async (req: Request): Promise<Response> => {
  // Handle CORS preflight requests from local HTML pages or browsers
  if (req.method === "OPTIONS") {
    return new Response("ok", { status: 200, headers: corsHeaders });
  }

  if (req.method !== "GET") {
    return jsonResponse(
      {
        success: false,
        error: "Method not allowed. Only GET requests are supported.",
      },
      405,
    );
  }

  const supabaseUrl = Deno.env.get("SUPABASE_URL");
  const serviceRoleKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");

  if (!supabaseUrl || !serviceRoleKey) {
    console.error("Missing required server environment variables.");
    return jsonResponse(
      {
        success: false,
        error: "Server configuration error.",
      },
      500,
    );
  }

  try {
    // Server-side Supabase client; service role key stays strictly on the server
    // so private loan records can be aggregated without exposing raw rows.
    const supabase = createClient(supabaseUrl, serviceRoleKey, {
      auth: {
        persistSession: false,
        autoRefreshToken: false,
      },
    });

    const { data: books, error: booksError } = await supabase
      .from("books")
      .select("id, title, author")
      .returns<BookRow[]>();

    if (booksError) {
      console.error("Database error fetching books:", booksError.message);
      return jsonResponse(
        {
          success: false,
          error: "Failed to fetch books from database.",
        },
        500,
      );
    }

    // Fetch all loan book_id entries in pages so counts stay accurate past 1,000 rows
    const pageSize = 1000;
    const allLoans: LoanRow[] = [];
    let from = 0;

    while (true) {
      const { data: loanPage, error: loansError } = await supabase
        .from("loans")
        .select("book_id")
        .range(from, from + pageSize - 1)
        .returns<LoanRow[]>();

      if (loansError) {
        console.error("Database error fetching loans:", loansError.message);
        return jsonResponse(
          {
            success: false,
            error: "Failed to fetch borrowing statistics from database.",
          },
          500,
        );
      }

      if (!loanPage || loanPage.length === 0) {
        break;
      }

      allLoans.push(...loanPage);
      if (loanPage.length < pageSize) {
        break;
      }
      from += pageSize;
    }

    const borrowCounts = new Map<string, number>();
    for (const loan of allLoans) {
      borrowCounts.set(loan.book_id, (borrowCounts.get(loan.book_id) ?? 0) + 1);
    }

    const popularBooks: PopularBook[] = (books ?? [])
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

    return jsonResponse(
      {
        success: true,
        data: popularBooks,
      },
      200,
    );
  } catch (err) {
    console.error("Unexpected error in popular-books function:", err);
    return jsonResponse(
      {
        success: false,
        error: "An unexpected server error occurred.",
      },
      500,
    );
  }
});
