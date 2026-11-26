/** @type {import('next').NextConfig} */
const nextConfig = {
  reactStrictMode: true,
  experimental: {
    // A photo of a certificate travels through a Server Action. The browser
    // downscales to 1568px JPEG first, but three of those base64-encoded still
    // clear the 1MB default, and the failure looks like a broken button.
    serverActions: { bodySizeLimit: "6mb" },
    // How long the browser may reuse a page it already has when you navigate
    // back to it. Next defaults a dynamic page to zero, so "Back to orders"
    // threw away the board and fetched all of it again — on a phone that is
    // several seconds of blank screen to be shown what you were just looking
    // at.
    //
    // Safe at 30s because every action that changes an order calls
    // revalidatePath("/orders"), and that clears this cache too: come back
    // after marking something shipped and you see it shipped. The window only
    // covers a board that nothing has changed, or that someone else changed
    // on another device, which was always a snapshot anyway.
    staleTimes: { dynamic: 30, static: 180 },
  },
};

export default nextConfig;
