import React from 'react';

interface SlideHeaderProps {
  title: string;
  subtitle?: string;
  slideNumber?: string;
}

export const SlideHeader: React.FC<SlideHeaderProps> = ({
  title,
  subtitle,
  slideNumber,
}) => {
  return (
    <header className="flex items-start justify-between gap-8 pb-7 border-b border-[var(--border)] shrink-0">
      <div>
        <h2 className="text-[52px] font-bold tracking-[-0.025em] leading-[1.1] text-[var(--ink)]">
          {title}
        </h2>
        {subtitle && (
          <p className="mt-2.5 text-[24px] leading-[1.4] text-[var(--ink-secondary)]">
            {subtitle}
          </p>
        )}
      </div>
      {slideNumber && (
        <span className="font-mono text-[18px] font-medium text-[var(--ink-muted)] pt-3 shrink-0">
          {slideNumber}
        </span>
      )}
    </header>
  );
};
