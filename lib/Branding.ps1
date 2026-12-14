# Public presentation fields are kept separate from monitoring credentials.
function Get-MonitorBranding([hashtable]$Values) {
    $brand = @{
        Name='MailFlow Monitor'; Description=''; PageTitle='Mail services status'; FooterText=''; LogoPath=''
        AccentColor=''; HeaderColor=''; HeaderTextColor=''
        DarkAccentColor=''; DarkHeaderColor=''; DarkHeaderTextColor=''
    }
    foreach ($key in @($brand.Keys)) {
        if ($Values -and $Values.ContainsKey($key)) { $brand[$key] = ([string]$Values[$key]).Trim() }
        if ($key.EndsWith('Color') -and $brand[$key] -and $brand[$key] -notmatch '\A#[0-9a-fA-F]{6}\z') {
            throw [ArgumentException]::new("[Branding] $key must be blank or a six-digit hex color (#RRGGBB).")
        }
    }
    if (-not $brand.PageTitle) { $brand.PageTitle = 'Mail services status' }
    # Allow only a same-origin image path. Each segment starts with a letter or digit.
    if ($brand.LogoPath -and $brand.LogoPath -notmatch '\A/(?:[a-z0-9][a-z0-9._-]*/)*[a-z0-9][a-z0-9._-]*\.(?:png|svg|jpe?g|webp|gif|avif)\z') {
        throw [ArgumentException]::new('[Branding] LogoPath must be blank or a site-root image path such as /assets/mailflow.svg.')
    }
    return $brand
}

function Get-BrandingTemplateFields([hashtable]$Values) {
    $brand = Get-MonitorBranding $Values
    $name = [Net.WebUtility]::HtmlEncode($brand.Name)
    $description = [Net.WebUtility]::HtmlEncode($brand.Description)
    $title = [Net.WebUtility]::HtmlEncode($brand.PageTitle)
    $browserTitle = if ($name -and $name -ne $title) { "$title | $name" } else { $title }

    $header = if ($name -or $description -or $brand.LogoPath) {
        $parts = @(
            if ($brand.LogoPath) { '<img class="brand-logo" src="{0}" alt="">' -f [Net.WebUtility]::HtmlEncode($brand.LogoPath) }
            if ($name -and $name -ne $title) {
                '<h1 class="brand-title">{0}<span class="visually-hidden"> — {1}</span></h1>' -f $name,$title
            } else { '<h1 class="brand-title">{0}</h1>' -f $title }
            if ($description) { '<span class="brand-name">{0}</span>' -f $description }
        )
        '<header class="site-header"><div class="shell header-content">{0}</div></header>' -f ($parts -join ' ')
    } else {
        '<h1 class="visually-hidden">{0}</h1>' -f $title
    }
    $footer = if ($brand.FooterText) { '<span class="footer-brand">{0}</span>' -f [Net.WebUtility]::HtmlEncode($brand.FooterText) } else { '' }

    # Scope each palette to its matching theme; the base stylesheet supplies unconfigured tokens.
    $rules = foreach ($theme in @('light','dark')) {
        $prefix = if ($theme -eq 'dark') { 'Dark' } else { '' }
        $accent = $brand["${prefix}AccentColor"]
        $bg = $brand["${prefix}HeaderColor"]
        $fg = $brand["${prefix}HeaderTextColor"]
        $declarations = @(
            if ($accent) { "--color-primary:$accent;--color-primary-hover:$accent;--color-tertiary:$accent;--color-blue-marine:$accent;" }
            if ($bg) { "--color-header:$bg;" }
            if ($fg) { "--color-on-header:$fg;" }
        )
        if ($declarations.Count) { '@media (prefers-color-scheme: {0}) {{ :root {{ {1} }} }}' -f $theme,($declarations -join ' ') }
    }
    return @{ HEADER_BRAND=$header; PAGE_TITLE=$title; BROWSER_TITLE=$browserTitle; FOOTER_BRAND=$footer; BRAND_STYLE=($rules -join "`n") }
}
