-- Et job, som API'et har lagt i queuen.
-- Et job, der aldrig får completed_at, er gået tabt.
CREATE TABLE jobs (
    id           int GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    steps        int NOT NULL CHECK (steps > 0),
    created_at   timestamptz NOT NULL DEFAULT now(),
    completed_at timestamptz -- sættes, når det sidste trin er udført
);

-- Én række, hver gang en worker modtager en message om et job.
-- Flere rækker for samme job betyder, at RabbitMQ har leveret det igen.
CREATE TABLE deliveries (
    id          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    job_id      int NOT NULL REFERENCES jobs (id),
    worker      text NOT NULL,     -- containerens hostname
    redelivered boolean NOT NULL,  -- RabbitMQ's redelivered-flag
    received_at timestamptz NOT NULL DEFAULT now(),
    outcome     text CHECK (outcome IN ('completed', 'handed_back'))
    -- outcome er tom, hvis workeren blev stoppet, før den nåede at afslutte
);

-- Den simulerede sideeffekt: én række, hver gang et trin bliver udført.
-- Der er bevidst ingen unik nøgle på (job_id, step),
-- så et trin, der er udført to gange, giver to rækker og kan tælles.
CREATE TABLE step_executions (
    id          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    job_id      int NOT NULL REFERENCES jobs (id),
    step        int NOT NULL,
    worker      text NOT NULL,
    executed_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX step_executions_job_step ON step_executions (job_id, step);
