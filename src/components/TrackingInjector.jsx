import { useEffect } from 'react';
import { base44 } from '@/api/base44Client';

export default function TrackingInjector() {
  useEffect(() => {
    const injectScripts = async () => {
      try {
        const configs = await base44.entities.ConfiguracoesRastreamento.list();
        if (!configs || configs.length === 0) return;

        const rawFb = String(configs[0]?.facebook_pixel_id || '').trim();
        const rawGtm = String(configs[0]?.google_tag_manager_id || '').trim();
        const facebook_pixel_id = /^\d{5,20}$/.test(rawFb) ? rawFb : '';
        const google_tag_manager_id = /^(GTM|G)-[A-Z0-9]{4,16}$/.test(rawGtm) ? rawGtm : '';

        // Facebook Pixel
        if (facebook_pixel_id && !document.getElementById('fb-pixel-script')) {
          const script = document.createElement('script');
          script.id = 'fb-pixel-script';
          script.textContent = `
            !function(f,b,e,v,n,t,s)
            {if(f.fbq)return;n=f.fbq=function(){n.callMethod?
            n.callMethod.apply(n,arguments):n.queue.push(arguments)};
            if(!f._fbq)f._fbq=n;n.push=n;n.loaded=!0;n.version='2.0';
            n.queue=[];t=b.createElement(e);t.async=!0;
            t.src=v;s=b.getElementsByTagName(e)[0];
            s.parentNode.insertBefore(t,s)}(window, document,'script',
            'https://connect.facebook.net/en_US/fbevents.js');
            fbq('init', '${facebook_pixel_id}');
            fbq('track', 'PageView');
          `;
          document.head.appendChild(script);

          const noscript = document.createElement('noscript');
          noscript.id = 'fb-pixel-noscript';
          const img = document.createElement('img');
          img.height = 1;
          img.width = 1;
          img.style.display = 'none';
          img.src = `https://www.facebook.com/tr?id=${encodeURIComponent(facebook_pixel_id)}&ev=PageView&noscript=1`;
          noscript.appendChild(img);
          document.head.appendChild(noscript);
        }

        // Google Tag Manager
        if (google_tag_manager_id && !document.getElementById('gtm-script')) {
          const gtmScript = document.createElement('script');
          gtmScript.id = 'gtm-script';
          gtmScript.textContent = `
            (function(w,d,s,l,i){w[l]=w[l]||[];w[l].push({'gtm.start':
            new Date().getTime(),event:'gtm.js'});var f=d.getElementsByTagName(s)[0],
            j=d.createElement(s),dl=l!='dataLayer'?'&l='+l:'';j.async=true;j.src=
            'https://www.googletagmanager.com/gtm.js?id='+i+dl;f.parentNode.insertBefore(j,f);
            })(window,document,'script','dataLayer','${google_tag_manager_id}');
          `;
          document.head.appendChild(gtmScript);

          const gtmNoscript = document.createElement('noscript');
          gtmNoscript.id = 'gtm-noscript';
          const iframe = document.createElement('iframe');
          iframe.src = `https://www.googletagmanager.com/ns.html?id=${encodeURIComponent(google_tag_manager_id)}`;
          iframe.height = '0';
          iframe.width = '0';
          iframe.style.display = 'none';
          iframe.style.visibility = 'hidden';
          gtmNoscript.appendChild(iframe);
          document.body.prepend(gtmNoscript);
        }
      } catch (e) {
        // silencioso — não bloqueia o app
      }
    };

    injectScripts();
  }, []);

  return null;
}