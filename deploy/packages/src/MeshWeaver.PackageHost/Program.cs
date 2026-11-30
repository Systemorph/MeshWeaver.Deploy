using MeshWeaver.PackageHost;

await PackageHostApp.Create(args).RunAsync();

namespace MeshWeaver.PackageHost
{
    /// <summary>The composition — one place, so the tests drive exactly what the image runs.</summary>
    public static class PackageHostApp
    {
        /// <summary>Builds the app. <paramref name="customize"/> lets a test swap the registry's
        /// HTTP handler, the clock or the host (TestServer) before the app is built.</summary>
        public static WebApplication Create(string[] args, Action<WebApplicationBuilder>? customize = null)
        {
            var builder = WebApplication.CreateSlimBuilder(args);
            builder.Services.Configure<PackageHostOptions>(builder.Configuration.GetSection(PackageHostOptions.SectionName));
            builder.Services.AddSingleton(TimeProvider.System);
            builder.Services.AddSingleton<GrantCache>();
            builder.Services.AddSingleton<PublicationShelf>();
            builder.Services.AddHttpClient<EntitlementClient>();
            customize?.Invoke(builder);

            var app = builder.Build();
            // A published root that is mounted but cannot be READ (an ACL, a share fault) answers every
            // route as /healthz does — 503 + Retry-After — never an unhandled 500. Absence is not this:
            // the routes classify FileNotFound / DirectoryNotFound themselves.
            app.Use(async (context, next) =>
            {
                try
                {
                    await next(context);
                }
                catch (Exception ex) when (!context.Response.HasStarted
                                           && (ex is UnauthorizedAccessException
                                               || ex is IOException and not FileNotFoundException and not DirectoryNotFoundException))
                {
                    var options = context.RequestServices.GetRequiredService<Microsoft.Extensions.Options.IOptions<PackageHostOptions>>().Value;
                    context.RequestServices.GetRequiredService<ILogger<PackageHostOptions>>()
                        .LogWarning(ex, "The published root could not be read");
                    context.Response.StatusCode = StatusCodes.Status503ServiceUnavailable;
                    context.Response.Headers.RetryAfter = options.RetryAfterSeconds.ToString(System.Globalization.CultureInfo.InvariantCulture);
                    await context.Response.WriteAsJsonAsync(new { error = $"the published root cannot be read ({ex.GetType().Name})" });
                }
            });
            app.MapPackageHost();
            // ONLY the routes above: anything else is 404 with no body worth reading.
            return app;
        }
    }
}
