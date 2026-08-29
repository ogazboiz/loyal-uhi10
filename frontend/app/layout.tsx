import type {Metadata} from "next";
import {Geist, Geist_Mono, Outfit} from "next/font/google";
import "./globals.css";

const geistSans = Geist({variable: "--font-geist-sans", subsets: ["latin"]});
const geistMono = Geist_Mono({variable: "--font-geist-mono", subsets: ["latin"]});
const outfit = Outfit({variable: "--font-display", subsets: ["latin"], weight: ["500", "600", "700"]});

export const metadata: Metadata = {
    title: "LOYAL",
    description:
        "A Uniswap v4 hook that turns LP tenure into yield. Fees ramp 1x to 3x over 30 days. Leave early, leave your winnings behind.",
};

export default function RootLayout({children}: Readonly<{children: React.ReactNode}>) {
    return (
        <html lang="en" className={`${geistSans.variable} ${geistMono.variable} ${outfit.variable} antialiased`}>
            <body className="min-h-screen">{children}</body>
        </html>
    );
}
