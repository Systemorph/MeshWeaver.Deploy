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
            app.MapPackageHost();
            // ONLY the routes above: anything else is 404 with no body worth reading.
            return app;
        }
    }
}
