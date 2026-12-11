FROM docker:cli
RUN apk add --no-cache nodejs npm && npm i -g supabase@3.4.0
ENTRYPOINT ["supabase"]
