import type { ReactNode } from "react";

export const metadata = {
  title: "GameVault",
  description: "Todo jogo tem uma história. Conte a sua.",
};

export default function RootLayout({ children }: { children: ReactNode }) {
  return (
    <html lang="pt-BR">
      <body style={{ margin: 0, background: "#0b0b0f", color: "#eee", fontFamily: "system-ui, sans-serif" }}>
        {children}
      </body>
    </html>
  );
}
